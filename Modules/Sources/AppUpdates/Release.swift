import Foundation
import CryptoKit

public struct UpdateFailure: LocalizedError {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

/// Publishing uses numeric vA.B.C tags. Build numbers must also increase.
public struct ReleaseVersion: Comparable, CustomStringConvertible, Sendable {
    private let parts: [Int]
    public init?(_ text: String) {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        let values = fields.compactMap { Int($0) }
        guard fields.count == 3, values.count == 3, values.allSatisfy({ (0...999999).contains($0) }),
              values.map(String.init).joined(separator: ".") == text else { return nil }
        parts = values
    }
    public static func < (a: Self, b: Self) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
    public var description: String { parts.map(String.init).joined(separator: ".") }
    public var label: String { description }
    public static func installed(_ bundle: Bundle = .main) -> Self? {
        (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(Self.init)
    }
}

public struct Release: Sendable {
    public static let repository = "marcusaure1ius/golos-app"
    public static let product = "Голос.app"
    public static let identifier = "com.golos.golos-meet"
    public static let helper = "Contents/Helpers/golos-updater"
    public static let archive = "golos-app-macOS-arm64.zip"
    public static let signature = archive + ".sig"
    public let version: ReleaseVersion
    public let preview: Bool
    public let notes: String
    let zip: Asset
    let seal: Asset
    public var size: String { ByteCountFormatter.string(fromByteCount: Int64(zip.size), countStyle: .file) }
    public var page: URL { URL(string: "https://github.com/\(Self.repository)/releases/tag/v\(version)")! }

    struct Asset: Decodable, Sendable {
        let name: String
        let state: String
        let id: Int
        let size: Int
        let digest: String?
        func verify(_ data: Data) throws {
            let actual = "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == size, digest == actual else {
                throw UpdateFailure("Загрузка повреждена. Текущая версия сохранена.")
            }
        }
    }
    private struct Entry: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let body: String?
        let assets: [Asset]
    }

    public static func newer(in data: Data, than installed: ReleaseVersion) throws -> Self? {
        try select([JSONDecoder().decode(Entry.self, from: data)], than: installed, previews: false)
    }

    static func latest(in data: Data, than installed: ReleaseVersion, previews: Bool) throws -> Self? {
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            throw UpdateFailure("Не удалось прочитать описание релиза на GitHub.")
        }
        return try select(entries, than: installed, previews: previews)
    }

    private static func select(_ entries: [Entry], than installed: ReleaseVersion, previews: Bool) throws -> Self? {
        let candidates = entries.compactMap { entry -> (Entry, ReleaseVersion)? in
            guard !entry.draft, previews || !entry.prerelease, entry.tag_name.hasPrefix("v"),
                  let v = ReleaseVersion(String(entry.tag_name.dropFirst())), v > installed else { return nil }
            return (entry, v)
        }
        guard let (entry, v) = candidates.max(by: { $0.1 < $1.1 }) else { return nil }
        func asset(_ name: String, maximum: Int) throws -> Asset {
            let matches = entry.assets.filter { $0.name == name }
            guard matches.count == 1, let file = matches.first,
                  file.state == "uploaded", file.id > 0, (1...maximum).contains(file.size),
                  let hash = file.digest, hash.hasPrefix("sha256:"), hash.utf8.count == 71,
                  hash.dropFirst(7).allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw UpdateFailure("Релиз \(v.label) ещё не готов к установке. Попробуйте позже.")
            }
            return file
        }
        let zip = try asset(archive, maximum: 192 * 1024 * 1024)
        let seal = try asset(signature, maximum: 128 * 1024)
        guard seal.id != zip.id else { throw UpdateFailure("Файлы обновления указаны неверно.") }
        let notes = String((entry.body ?? "").prefix(1200)).trimmingCharacters(in: .whitespacesAndNewlines)
        return Release(version: v, preview: entry.prerelease, notes: notes, zip: zip, seal: seal)
    }
}
