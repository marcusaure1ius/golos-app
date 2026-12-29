import XCTest
import Foundation
import CryptoKit
@testable import AppUpdates

final class UpdateTests: XCTestCase {
    private let current = ReleaseVersion("0.9.0")!
    private func entry(_ tag: String, draft: Bool = false, prerelease: Bool = false, zip: Data = Data([1]),
                       seal: Data = Data([2]), duplicate: Bool = false) throws -> Data {
        func file(_ name: String, _ data: Data, id: Int) -> [String: Any] {
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return ["name": name, "id": id, "size": data.count, "state": "uploaded", "digest": "sha256:" + sha]
        }
        var list = [file(Release.archive, zip, id: 11), file(Release.signature, seal, id: 12)]
        if duplicate { list.append(list[0]) }
        return try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": list, "body": "Исправления."
        ])
    }

    func testPreviewChannelAndNumericOrdering() throws {
        let entries = try [entry("v1.1.0"), entry("v1.11.0", draft: true),
                           entry("v1.10.0", prerelease: true), entry("v1.2.0")]
        let list = Data(("[" + entries.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ",") + "]").utf8)
        XCTAssertEqual(try Release.latest(in: list, than: current, previews: false)?.version.description, "1.2.0")
        XCTAssertEqual(try Release.latest(in: list, than: current, previews: true)?.version.description, "1.10.0")
        XCTAssertNil(try Release.latest(in: Data("[]".utf8), than: current, previews: true))
        XCTAssertThrowsError(try Release.latest(in: Data("{}".utf8), than: current, previews: true))
    }

    func testOnlyNewerPublishedStableTags() throws {
        XCTAssertTrue(ReleaseVersion("0.10.0")! > current)
        XCTAssertTrue(ReleaseVersion("1.0.0")! > current)
        XCTAssertTrue(ReleaseVersion("0.9.1")! > current)
        for text in ["0.11.0", "v0.9", "v00.12.0", "v0.9.1-beta", "v0.8.9", "v0.9.0", "v1.1.1/..", "v0.-1.1", "v1.0.0.0"] {
            XCTAssertNil(try Release.newer(in: entry(text), than: current))
        }
        XCTAssertNil(try Release.newer(in: entry("v1.0.0", draft: true), than: current))
        XCTAssertNil(try Release.newer(in: entry("v1.0.0", prerelease: true), than: current))
        let release = try XCTUnwrap(Release.newer(in: entry("v0.10.0"), than: current))
        XCTAssertEqual(release.version.label, "0.10.0")
        XCTAssertEqual(release.page.absoluteString, "https://github.com/marcusaure1ius/golos-app/releases/tag/v0.10.0")
        XCTAssertEqual(release.notes, "Исправления.")
    }

    func testPublicReleaseRequestsIgnoreEmbeddedURLsAndAccountSettings() throws {
        var response = try XCTUnwrap(JSONSerialization.jsonObject(with: entry("v1.1.0")) as? [String: Any])
        var assets = try XCTUnwrap(response["assets"] as? [[String: Any]])
        for i in assets.indices {
            assets[i]["url"] = "https://other.invalid/leak"
            assets[i]["browser_download_url"] = "file:///unexpected"
        }
        response["assets"] = assets
        let feed = try JSONSerialization.data(withJSONObject: [response])
        let release = try XCTUnwrap(Release.latest(in: feed, than: current, previews: false))
        let base = "https://api.github.com/repos/marcusaure1ius/golos-app/releases"
        let calls: [(Release.Asset?, String)] = [(nil, "?per_page=100"), (release.zip, "/assets/11"),
                                                (release.seal, "/assets/12")]
        for (asset, suffix) in calls {
            let request = GitHubUpdates.publicRequest(for: asset)
            XCTAssertEqual(request.path, "/usr/bin/curl")
            let args = request.arguments
            XCTAssertEqual(args.first, "-q", "Не читать настройки пользователя из .curlrc")
            func values(_ flag: String) -> [String] {
                zip(args, args.dropFirst()).compactMap { $0.0 == flag ? $0.1 : nil }
            }
            XCTAssertEqual(values("--url"), [base + suffix])
            XCTAssertEqual(values("--header"), [asset == nil ? "Accept: application/vnd.github+json" : "Accept: application/octet-stream"])
            XCTAssertEqual(values("--proto"), ["=https"])
            XCTAssertEqual(values("--proto-redir"), ["=https"])
            XCTAssertTrue(args.contains("--fail") && args.contains("--location"))
            XCTAssertTrue(Set(args).isDisjoint(with: ["--netrc", "--user", "--insecure", "-k", "-u", "--config", "-K"]))
        }
    }

    func testFailsClosedOnBadAssetsOrDigest() throws {
        XCTAssertThrowsError(try Release.newer(in: Data(), than: current))
        XCTAssertThrowsError(try Release.newer(in: entry("v1.0.0", seal: Data()), than: current))
        XCTAssertThrowsError(try Release.newer(in: entry("v1.0.0", duplicate: true), than: current))
        let release = try XCTUnwrap(Release.newer(in: entry("v0.9.1"), than: current))
        XCTAssertNoThrow(try release.zip.verify(Data([1])))
        XCTAssertThrowsError(try release.zip.verify(Data([3])))
        XCTAssertThrowsError(try release.zip.verify(Data([1, 2])))
    }

    func testBoundedProcess() throws {
        let data = try LocalCommand.run("/usr/bin/printf", ["ok"], limit: 2, failure: "failure")
        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertThrowsError(try LocalCommand.run("/usr/bin/printf", ["long"], limit: 2, failure: "failure"))
        XCTAssertThrowsError(try LocalCommand.run("/usr/bin/false", [], failure: "failure"))
        XCTAssertThrowsError(try LocalCommand.run("/bin/sleep", ["1"], timeout: 0.06, failure: "failure"))
    }

    func testProgressCountsActualBytes() throws {
        var sizes = [Int]()
        let data = try LocalCommand.run("/usr/bin/printf", ["Голос"], failure: "read") { sizes.append($0) }
        XCTAssertEqual(sizes.last, "Голос".utf8.count)
        XCTAssertEqual(sizes.last, data.count)
        XCTAssertTrue(zip(sizes, sizes.dropFirst()).allSatisfy { $0 < $1 })
    }

    func testSlowProgressExtendsOnlyIdleDeadline() throws {
        var stream = TransferDeadline(start: 10, timeout: 1800, idle: 120)
        for t in stride(from: 110.0, through: 1710.0, by: 100) {
            try stream.check(at: t)
            stream.advanced(at: t)
        }
        XCTAssertThrowsError(try stream.check(at: 1810))
        var stalled = TransferDeadline(start: 0, timeout: 1800, idle: 120)
        stalled.advanced(at: 30)
        try stalled.check(at: 149)
        XCTAssertThrowsError(try stalled.check(at: 150))
        var fixed = TransferDeadline(start: 0, timeout: 20, idle: nil)
        fixed.advanced(at: 19)
        XCTAssertThrowsError(try fixed.check(at: 20))
    }

    func testInterruptedArchiveRetriesOnceFromZero() throws {
        let payload = Data([0x50, 0x4b, 3, 4, 1, 2, 3])
        let archive = try XCTUnwrap(Release.newer(in: entry("v1.0.0", zip: payload), than: current)).zip
        var reads = 0, resets = [Int]()
        let result = try GitHubUpdates.download(archive, received: { resets.append($0) }) {
            reads += 1
            if reads == 1 {
                return try LocalCommand.run("/usr/bin/awk", [#"BEGIN { printf "PK%c%c", 3, 4; exit 1 }"#],
                                            limit: payload.count, retryPrefix: GitHubUpdates.zipHeader, failure: "failed")
            }
            return payload
        }
        XCTAssertEqual(result, payload)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(resets, [0])
        reads = 0
        XCTAssertThrowsError(try GitHubUpdates.download(archive, received: { _ in }) {
            reads += 1
            return payload.prefix(5)
        })
        XCTAssertEqual(reads, 2)
    }

    func testErrorBodyOnStandardOutputDoesNotTriggerArchiveRetry() throws {
        let archive = try XCTUnwrap(Release.newer(in: entry("v1.0.0", zip: Data(count: 128)), than: current)).zip
        var reads = 0
        XCTAssertThrowsError(try GitHubUpdates.download(archive, received: { _ in XCTFail() }) {
            reads += 1
            return try LocalCommand.run("/usr/bin/awk", [#"BEGIN { print "{\"message\":\"Forbidden\"}"; exit 1 }"#],
                                        limit: archive.size, retryPrefix: GitHubUpdates.zipHeader, failure: "denied")
        }) { XCTAssertEqual($0.localizedDescription, "denied") }
        XCTAssertEqual(reads, 1)
    }

    func testNoRetryForInvalidDigestCancellationOrAccessError() throws {
        let archive = try XCTUnwrap(Release.newer(in: entry("v1.0.0"), than: current)).zip
        for error: Error? in [nil, CancellationError(), UpdateFailure("access")] {
            var reads = 0
            XCTAssertThrowsError(try GitHubUpdates.download(archive, received: { _ in XCTFail() }) {
                reads += 1
                if let error { throw error }
                return Data([9])
            })
            XCTAssertEqual(reads, 1)
        }
    }

    func testOneInstanceDuringUpdateAndAfterRollback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var old: LaunchGuard? = try LaunchGuard.enter(relaunch: false, in: root)
        XCTAssertNotNil(old)
        XCTAssertThrowsError(try LaunchGuard.enter(relaunch: false, in: root))
        var helper: LaunchGuard? = try LaunchGuard.reserveUpdate(in: root)
        XCTAssertNotNil(helper)
        XCTAssertThrowsError(try LaunchGuard.reserveUpdate(in: root))
        XCTAssertThrowsError(try LaunchGuard.enter(relaunch: true, in: root))
        old = nil
        // A Dock request between termination and the swap must not re-open the old bundle.
        XCTAssertThrowsError(try LaunchGuard.enter(relaunch: false, in: root))
        var replacement: LaunchGuard? = try LaunchGuard.enter(relaunch: true, in: root)
        XCTAssertNotNil(replacement)
        XCTAssertThrowsError(try LaunchGuard.enter(relaunch: true, in: root))
        replacement = nil
        let restored = try LaunchGuard.enter(relaunch: true, in: root)
        helper = nil
        try withExtendedLifetime(restored) {
            XCTAssertThrowsError(try LaunchGuard.enter(relaunch: false, in: root))
        }
    }

    func testHelperInheritsReservationWithoutAnUnprotectedInterval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Process()
        first.executableURL = URL(fileURLWithPath: "/bin/sleep")
        first.arguments = ["0.5"]
        try LaunchGuard.startUpdater(first, in: root)
        let second = Process()
        second.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        XCTAssertThrowsError(try LaunchGuard.startUpdater(second, in: root))
        XCTAssertEqual(second.processIdentifier, 0)
        XCTAssertThrowsError(try LaunchGuard.enter(relaunch: false, in: root))
        first.waitUntilExit()
        XCTAssertNoThrow(try LaunchGuard.enter(relaunch: false, in: root))
    }

    func testCancellationAfterFirstFileLeavesOnlyOriginalBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        let app = root.appendingPathComponent(Release.product, isDirectory:true)
        let contents = app.appendingPathComponent("Contents", isDirectory:true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let data = try PropertyListSerialization.data(fromPropertyList:[
            "CFBundleIdentifier": Release.identifier, "CFBundleExecutable":"Голос", "CFBundlePackageType":"APPL",
            "CFBundleShortVersionString":current.description, "CFBundleVersion":"9", "LSMinimumSystemVersion":"15.2"
        ],format:.xml,options:0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        let release = try XCTUnwrap(Release.newer(in: entry("v0.10.0"), than: current))
        var attempts = [String]()
        var events = [UpdateProgress]()
        XCTAssertThrowsError(try Installation.prepare(release, to: app, progress: { events.append($0) }) { file in
            attempts.append(file.name)
            if file.name == Release.archive { throw CancellationError() }
            return Data([2])
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(attempts,[Release.signature,Release.archive])
        XCTAssertEqual(events, [.downloading(0, total: 1)])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [Release.product])
        XCTAssertEqual(try AppMetadata(app).version, current)
    }

    func testAtomicSwapAndRollbackPreserveSiblings() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let job = try Installation(target: root.appendingPathComponent(Release.product), version: current, nonce: UUID())
        for (path, value) in [(job.target, "old"), (job.candidate, "new"), (root.appendingPathComponent("Runtime"), "keep")] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            try Data(value.utf8).write(to: path.appendingPathComponent("check"))
        }
        func read(_ dir: URL) throws -> String { try String(contentsOf: dir.appendingPathComponent("check"), encoding:.utf8) }
        XCTAssertThrowsError(try job.validate())
        XCTAssertThrowsError(try job.acknowledge())
        try job.swap()
        XCTAssertEqual(try read(job.target), "new")
        XCTAssertEqual(try read(job.candidate), "old")
        try job.swap()
        XCTAssertEqual(try read(job.target), "old")
        XCTAssertEqual(try read(root.appendingPathComponent("Runtime")), "keep")
        XCTAssertThrowsError(try Installation(target: root, version: current, nonce: UUID()))
    }
}
