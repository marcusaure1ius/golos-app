import Foundation
import CryptoKit
import Testing
@testable import DictationKit

/// All responses are local, including redirects, errors and cancelled tasks.
private final class FixtureModelProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let target = request.url, target.host == "transfer.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let range = request.value(forHTTPHeaderField: "Range")
        var headers = [String: String]()
        let body: String
        var code = 200
        switch target.lastPathComponent {
        case "reject-range" where range != nil: code = 416; body = "no"
        case "wrong-offset" where range == nil: body = "abcdef"
        case "always-416": code = 416; body = "no"
        case "resume", "wrong-offset":
            guard range == "bytes=3-" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            code = 206
            headers["Content-Range"] = target.lastPathComponent == "resume" ? "bytes 3-5/6" : "bytes 0-2/6"
            body = "def"
        case "bad-checksum": body = "abcxyz"
        case "short": body = "abc"
        case "too-long": body = "abcdefg"
        case "unavailable": code = 503; body = "busy"
        case "stall": body = "abc"
        default: body = "abcdef"
        }
        let response = HTTPURLResponse(url: target, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        if target.lastPathComponent == "stall" {
            // Signal from the fixture itself: URLSession may buffer tiny
            // responses until EOF, which the stalled server never sends.
            NotificationCenter.default.post(name: .init("test.modeltransfer.stalled"), object: nil)
            return
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct SpeechModelTransferTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var model: URL { root.appendingPathComponent("model.onnx") }
        var partial: URL { root.appendingPathComponent(".model.onnx.partial") }
        var vocab: URL { root.appendingPathComponent("vocab.txt") }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func install(_ name: String, second: String? = nil,
                     report: @escaping SpeechModelTransfer.Report = { _ in }) async throws {
            func asset(_ path: String, _ file: String) -> ModelFile {
                let sha = SHA256.hash(data: Data("abcdef".utf8)).map { String(format: "%02x", $0) }.joined()
                return ModelFile(url: URL(string: "https://transfer.invalid/" + path)!,
                                 relativePath: file, sha256: sha, sizeBytes: 6)
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FixtureModelProtocol.self]
            config.timeoutIntervalForRequest = 6
            var files = [asset(name, "model.onnx")]
            if let second { files.append(asset(second, "vocab.txt")) }
            try await SpeechModelTransfer.install(.init(id: "fake", displayName: "Stub", files: files),
                                                  in: root, configuration: config, report: report)
        }
    }

    @Test func wrongDigestFallsBackAndRepairRevalidatesWithoutRestart() async throws {
        let current = try Fixture(), previous = try Fixture()
        defer { current.remove(); previous.remove() }
        let good = Data("abcdef".utf8), broken = Data("abcdeX".utf8)
        let digest = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()
        let model = ModelDescriptor(id: "fake", displayName: "Stub", files: ["model.onnx", "vocab.txt"].map {
            ModelFile(url: current.root, relativePath: $0, sha256: digest, sizeBytes: 6)
        })
        let locations = GigaAMInstallation(primary: current.root, previous: previous.root)
        try broken.write(to: current.model)
        try good.write(to: current.vocab)
        try good.write(to: previous.model)
        try good.write(to: previous.vocab)
        #expect(model.isComplete(in: current.root)) // Size alone is inconclusive.
        #expect(await locations.verifiedDirectory(for: model) == previous.root)
        #expect(!model.isComplete(in: current.root))
        #expect(locations.directory(for: model) == previous.root)
        try broken.write(to: previous.vocab)
        #expect(await locations.verifiedDirectory(for: model) == nil)
        #expect(!model.isComplete(in: locations.directory(for: model)))
        try await current.install("full", second: "unavailable") // Valid vocabulary must not be downloaded again.
        #expect(await locations.verifiedDirectory(for: model) == current.root)
        #expect(try Data(contentsOf: current.model) == good)
        #expect(try Data(contentsOf: previous.vocab) == broken)
        try broken.write(to: current.model, options: .atomic)
        #expect(await locations.verifiedDirectory(for: model) == nil)
        try good.write(to: current.model, options: .atomic)
        #expect(await locations.verifiedDirectory(for: model) == current.root)
    }

    @Test @MainActor func partialModelOffersRepairAndMissingModelOffersInstallation() async throws {
        let location = try Fixture()
        defer { location.remove() }
        let installer = SpeechModelInstaller()
        installer.installation = .init(primary: location.root)
        #expect(!installer.installed && !installer.repairNeeded)
        try Data("short".utf8).write(to: location.vocab)
        await installer.checkInstallation()
        #expect(!installer.checking && !installer.installed && installer.repairNeeded)
        #expect(try Data(contentsOf: location.vocab) == Data("short".utf8))
        #expect(installer.fraction == nil)
    }

    @Test func resumeChecksTheWholeFileIncludingExistingBytes() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data("bad".utf8).write(to: f.partial)
        await #expect(throws: SpeechModelTransfer.Failure.invalidContent) { try await f.install("resume") }
        #expect(!FileManager.default.fileExists(atPath: f.model.path))
        #expect(!FileManager.default.fileExists(atPath: f.partial.path))
        try Data("abc".utf8).write(to: f.partial)
        try await f.install("resume")
        #expect(try Data(contentsOf: f.model) == Data("abcdef".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.partial.path))
    }

    @Test(arguments: ["wrong-offset", "reject-range", "full"])
    func brokenResumeServersRecoverFromOneFreshRequest(_ mode: String) async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data("abc".utf8).write(to: f.partial)
        try await f.install(mode)
        #expect(try Data(contentsOf: f.model) == Data("abcdef".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.partial.path))
    }

    @Test func brokenFullRequestDoesNotLoopOrPublishAPartial() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data("abc".utf8).write(to: f.partial)
        await #expect(throws: SpeechModelTransfer.Failure.invalidRange) { try await f.install("always-416") }
        #expect(!FileManager.default.fileExists(atPath: f.partial.path))
        #expect(!FileManager.default.fileExists(atPath: f.model.path))
    }

    @Test(arguments: ["short", "too-long", "unavailable", "bad-checksum"])
    func noFileIsReplacedBeforeBothAreVerified(_ response: String) async throws {
        let f = try Fixture()
        defer { f.remove() }
        let old = Data("oldone".utf8)
        try old.write(to: f.model)
        await #expect(throws: (any Error).self) { try await f.install("full", second: response) }
        #expect(try Data(contentsOf: f.model) == old)
        #expect(!FileManager.default.fileExists(atPath: f.vocab.path))
        try await f.install("unavailable", second: "full")
        #expect(try Data(contentsOf: f.model) == Data("abcdef".utf8))
        #expect(try Data(contentsOf: f.vocab) == Data("abcdef".utf8))
    }

    @Test func truncatedResponseRemainsResumableButCannotBeOpenedAsAModel() async throws {
        let f = try Fixture()
        defer { f.remove() }
        await #expect(throws: SpeechModelTransfer.Failure.invalidContent) { try await f.install("short") }
        #expect(try Data(contentsOf: f.partial) == Data("abc".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.model.path))
        try await f.install("resume")
        #expect(try Data(contentsOf: f.model) == Data("abcdef".utf8))
    }

    @Test func stagingLinkDoesNotOverwriteAnUnrelatedFile() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let untouched = Data("keep".utf8)
        try untouched.write(to: f.vocab)
        try FileManager.default.createSymbolicLink(at: f.partial, withDestinationURL: f.vocab)
        await #expect(throws: SpeechModelTransfer.Failure.unsafeLocation) { try await f.install("full") }
        #expect(try Data(contentsOf: f.vocab) == untouched)
    }

    @Test(.timeLimit(.minutes(1))) func cancellationFinishesEvenWhenNoMoreChunksArrive() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let (stream, signal) = AsyncStream<Void>.makeStream()
        let observer = NotificationCenter.default.addObserver(forName: .init("test.modeltransfer.stalled"),
                                                               object: nil, queue: nil) { _ in signal.yield(()) }
        defer { NotificationCenter.default.removeObserver(observer) }
        let task = Task {
            defer { signal.finish() }
            try await f.install("stall")
        }
        var arrived = false
        for await _ in stream { arrived = true; break }
        task.cancel()
        #expect(arrived)
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: f.model.path))
        try await f.install("full")
        #expect(try Data(contentsOf: f.model) == Data("abcdef".utf8))
    }
}
