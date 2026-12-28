import Foundation

/// Use the signing certificate of the installed build as the local trust anchor, not data from GitHub.
enum Trust {
    private static let rejected = "Подпись обновления не совпадает с установленным приложением. Обновление отменено."
    static func signer(of file: URL, identifier: String, detached signature: URL? = nil) throws -> Data {
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent("golos-cert-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: prefix) }
        let cert = prefix.appendingPathComponent("signer")
        let args = signature.map { ["--detached", $0.path] } ?? []
        let requirement = "identifier \"\(identifier)\" and anchor apple generic"
        try LocalCommand.run("/usr/bin/codesign", ["--verify", "--strict", "--verbose=1", "-R=" + requirement] + args + [file.path],
                             failure: rejected)
        try LocalCommand.run("/usr/bin/codesign", ["--display", "--extract-certificates=" + cert.path] + args + [file.path],
                             failure: rejected)
        guard let der = try? Data(contentsOf: prefix.appendingPathComponent("signer0")), !der.isEmpty else { throw UpdateFailure(rejected) }
        return der
    }

    static func validatePackage(_ zip: URL, signature: URL, current: URL, version: ReleaseVersion) throws {
        let installed = try signer(of: current, identifier: Release.identifier)
        let downloaded = try signer(of: zip, identifier: Release.identifier + ".update." + version.description,
                                    detached: signature)
        guard installed == downloaded else { throw UpdateFailure(rejected) }
    }

    static func validatePair(_ current: URL, _ candidate: URL, version: ReleaseVersion) throws {
        let cert = try signer(of: current, identifier: Release.identifier)
        guard try signer(of: candidate, identifier: Release.identifier) == cert,
              try signer(of: candidate.appendingPathComponent(Release.helper), identifier: Release.identifier + ".updater") == cert
        else { throw UpdateFailure(rejected) }
        let old = try AppMetadata(current), new = try AppMetadata(candidate)
        guard old.version < new.version, old.build < new.build, new.version == version else {
            throw UpdateFailure("Версия файла не совпадает с релизом или уже установлена.")
        }
        guard new.compatible else { throw UpdateFailure("Для этой версии нужна более новая macOS.") }
    }
}

/// Read from disk, avoiding CFBundle's cache after the atomic swap.
struct AppMetadata {
    let version: ReleaseVersion
    let build: Int
    let compatible: Bool
    init(_ url: URL) throws {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == Release.identifier,
              info["CFBundleExecutable"] as? String == "Голос",
              info["CFBundlePackageType"] as? String == "APPL",
              let v = info["CFBundleShortVersionString"] as? String, let version = ReleaseVersion(v),
              let b = info["CFBundleVersion"] as? String, let build = Int(b), build >= 1,
              let minimum = info["LSMinimumSystemVersion"] as? String else {
            throw UpdateFailure("Повреждены сведения о версии приложения.")
        }
        self.version = version
        self.build = build
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let name = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        compatible = name.compare(minimum, options: .numeric) != .orderedAscending
    }
}
