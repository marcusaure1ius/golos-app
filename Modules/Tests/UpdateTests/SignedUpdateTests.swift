import XCTest
import Foundation
import CryptoKit
@testable import AppUpdates

/// Opt in with Scripts/test-update.sh. All launches use a throwaway app, an invisible test window and an empty library.
final class SignedUpdateTests: XCTestCase {
    func testSignedReplacement() throws { try exercise(broken: false) }
    func testFailedLaunchRollsBack() throws { try exercise(broken: true) }

    private func exercise(broken: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["GOLOS_UPDATE_TEST_DIR"] else {
            throw XCTSkip("Для подписанного прогона запустите Scripts/test-update.sh")
        }
        let root = URL(fileURLWithPath: path)
        let input = root.appendingPathComponent(broken ? "broken" : "working")
        let target = root.appendingPathComponent(broken ? "rollback" : "upgrade").appendingPathComponent(Release.product)
        let fm = FileManager.default
        let old = try AppMetadata(target)
        let expected = try AppMetadata(input.appendingPathComponent(Release.product))
        guard old.version < expected.version, old.build < expected.build else {
            XCTFail("Для теста укажите установленную сборку старше проверяемой.")
            return
        }
        print("Testing update \(old.version) -> \(expected.version), rollback=\(broken)")
        var assets = [[String: Any]]()
        var payload = [String: Data]()
        for (i, name) in [Release.archive, Release.signature].enumerated() {
            let data = try Data(contentsOf: input.appendingPathComponent(name))
            payload[name] = data
            let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            assets.append(["name": name, "id": i+1, "size": data.count, "state": "uploaded", "digest": "sha256:" + sha])
        }
        let response = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v" + expected.version.description, "draft": false, "prerelease": false, "assets": assets
        ])
        let release = try XCTUnwrap(Release.newer(in: response, than: old.version))
        let sibling = target.deletingLastPathComponent().appendingPathComponent("sentinel")
        try Data("unchanged".utf8).write(to: sibling)
        // Change the actual archive and recompute the GitHub checksum. Only the detached signature can detect this.
        if !broken {
            var tampered = try XCTUnwrap(payload[Release.archive])
            tampered[100] ^= 1
            var damaged = assets
            damaged[0]["digest"] = "sha256:" + SHA256.hash(data: tampered).map { String(format: "%02x", $0) }.joined()
            let corrupt = try XCTUnwrap(Release.newer(in: JSONSerialization.data(withJSONObject: [
                "tag_name": "v" + expected.version.description, "draft": false, "prerelease": false, "assets": damaged
            ]), than: old.version))
            XCTAssertThrowsError(try Installation.prepare(corrupt, to: target) { file in
                let data = file.name == Release.archive ? tampered : try XCTUnwrap(payload[file.name])
                try file.verify(data)
                return data
            }) { error in XCTAssertTrue(error.localizedDescription.contains("Подпись"), error.localizedDescription) }
            XCTAssertEqual(try AppMetadata(target).version, old.version)
        }
        let job: Installation
        if !broken && ProcessInfo.processInfo.environment["GOLOS_TEST_RELEASE"] == "1" {
            let online = try XCTUnwrap(GitHubUpdates.check(current: old.version, previews: true))
            guard online.version == expected.version else {
                XCTFail("Опубликованный релиз отличается от проверяемого.")
                return
            }
            XCTAssertNil(try GitHubUpdates.check(current: expected.version, previews: true))
            job = try Installation.download(online, to: target)
        } else {
            var stages = [UpdateProgress]()
            job = try Installation.prepare(release, to: target, progress: { stages.append($0) }) { file in
                let data = try XCTUnwrap(payload[file.name])
                try file.verify(data)
                return data
            }
            XCTAssertEqual(stages, [.downloading(0, total: release.zip.size), .verifying, .unpacking, .validating])
        }
        XCTAssertFalse(job.confirmed)
        try job.validate()
        let prior = Process()
        let keepAlive = Pipe()
        prior.executableURL = URL(fileURLWithPath: "/bin/cat")
        prior.standardInput = keepAlive
        try prior.run()
        defer { try? keepAlive.fileHandleForWriting.close() }
        let worker = Process()
        worker.executableURL = job.helper
        worker.arguments = [String(prior.processIdentifier), job.version.description, job.nonce.uuidString, "--verify-relaunch"]
        try worker.run()
        // A previously shipped helper may predate the launch reservation.
        if ProcessInfo.processInfo.environment["GOLOS_UPDATE_FROM"] == nil {
            let folder = target.deletingLastPathComponent()
            let marker = folder.appendingPathComponent(Release.identifier + ".updating.lock")
            for _ in 0..<200 where !fm.fileExists(atPath: marker.path) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertTrue(fm.fileExists(atPath: marker.path))
            XCTAssertThrowsError(try LaunchGuard.enter(relaunch: false, in: folder))
        }
        try keepAlive.fileHandleForWriting.close()
        prior.waitUntilExit()
        worker.waitUntilExit()
        XCTAssertEqual(worker.terminationStatus, broken ? 7 : 0)
        XCTAssertFalse(fm.fileExists(atPath: job.staging.path))
        XCTAssertEqual(try AppMetadata(target).version, broken ? old.version : expected.version)
        XCTAssertEqual(try String(contentsOf: sibling, encoding:.utf8), "unchanged")
        XCTAssertEqual(try Trust.signer(of: target, identifier: Release.identifier),
                       try Trust.signer(of: input.appendingPathComponent(Release.product), identifier: Release.identifier))
    }
}
