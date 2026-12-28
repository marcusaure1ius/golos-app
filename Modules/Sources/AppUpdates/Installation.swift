import Foundation
import Darwin

public enum UpdateProgress: Equatable, Sendable {
    case connecting, downloading(Int, total: Int), verifying, unpacking, validating, restarting
}

/// Only the application bundle changes. The staging directory is private and on the same volume as the destination.
public struct Installation: Sendable {
    public let target: URL
    public let version: ReleaseVersion
    public let nonce: UUID
    public var staging: URL { target.deletingLastPathComponent().appendingPathComponent(".golos-app-\(nonce.uuidString)", isDirectory: true) }
    public var candidate: URL { staging.appendingPathComponent(Release.product, isDirectory: true) }
    public var receipt: URL { staging.appendingPathComponent("ready") }
    public var helper: URL { target.appendingPathComponent(Release.helper) }

    public init(target: URL, version: ReleaseVersion, nonce: UUID) throws {
        let app = target.resolvingSymlinksInPath().standardizedFileURL
        guard app.lastPathComponent == Release.product, !app.path.contains("/AppTranslocation/"),
              FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw UpdateFailure("Переместите Голос.app в «Программы» своей учётной записи и откройте его оттуда.")
        }
        self.target = app
        self.version = version
        self.nonce = nonce
    }

    public static func download(_ release: Release, to target: URL,
                                progress: (UpdateProgress) -> Void = { _ in }) throws -> Self {
        try prepare(release, to: target, progress: progress) { asset in
            try GitHubUpdates.fetch(asset) { count in
                if asset.name == Release.archive { progress(.downloading(count, total: asset.size)) }
            }
        }
    }

    static func prepare(_ release: Release, to target: URL, progress: (UpdateProgress) -> Void = { _ in },
                        fetch: (Release.Asset) throws -> Data) throws -> Self {
        try Task.checkCancellation()
        let job = try Self(target: target, version: release.version, nonce: UUID())
        let fm = FileManager.default
        guard let old = try? AppMetadata(job.target), old.version < release.version else {
            throw UpdateFailure("Проверьте установленную версию и повторите поиск обновлений.")
        }
        let parent = job.target.deletingLastPathComponent()
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           free < release.zip.size * 5 + 16 * 1024 * 1024 {
            throw UpdateFailure("Освободите немного места для установки обновления.")
        }
        try fm.createDirectory(at: job.staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let signature = job.staging.appendingPathComponent(Release.signature)
            let zip = job.staging.appendingPathComponent(Release.archive)
            try fetch(release.seal).write(to: signature, options: .withoutOverwriting)
            try Task.checkCancellation()
            progress(.downloading(0, total: release.zip.size))
            try fetch(release.zip).write(to: zip, options: .withoutOverwriting)
            try Task.checkCancellation()
            progress(.verifying)
            try Trust.validatePackage(zip, signature: signature, current: job.target, version: release.version)
            progress(.unpacking)
            try LocalCommand.run("/usr/bin/ditto", ["-x", "-k", zip.path, job.staging.path],
                                 failure: "Не удалось распаковать обновление.")
            try fm.removeItem(at: zip)
            try fm.removeItem(at: signature)
            progress(.validating)
            try job.validate()
            try Task.checkCancellation()
            return job
        } catch {
            try? fm.removeItem(at: job.staging)
            throw error
        }
    }

    public func validate() throws {
        let fm = FileManager.default
        let info = try fm.attributesOfItem(atPath: staging.path)
        guard info[.type] as? FileAttributeType == .typeDirectory,
              info[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              info[.posixPermissions] as? NSNumber == NSNumber(value: 0o700),
              try fm.contentsOfDirectory(atPath: staging.path) == [Release.product],
              candidate.resolvingSymlinksInPath().path == candidate.path,
              target.resolvingSymlinksInPath().path == target.path else {
            throw UpdateFailure("Папка обновления изменилась. Повторите загрузку.")
        }
        try Trust.validatePair(target, candidate, version: version)
    }

    /// Atomic exchange keeps the old bundle available even on an interrupted relaunch.
    public func swap() throws {
        guard renamex_np(target.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateFailure("macOS не смогла заменить приложение в этой папке.")
        }
    }
    public var confirmed: Bool {
        (try? String(contentsOf: receipt, encoding: .utf8)) == version.description
    }

    public func acknowledge() throws {
        guard (try AppMetadata(target)).version == version,
              (try AppMetadata(candidate)).version < version,
              staging.resolvingSymlinksInPath().path == staging.path else {
            throw UpdateFailure("Не удалось подтвердить запуск новой версии.")
        }
        try Data(version.description.utf8).write(to: receipt, options: .withoutOverwriting)
    }
}
