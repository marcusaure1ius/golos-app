import Foundation
import Testing
@testable import DictationKit

extension DictationCoordinatorTests {
    /// Fake child with the actual line protocol and stdin pipe. Never captures
    /// audio. The process waits for EOF after its last scripted response.
    private func stubRecognizer(_ body: String) throws -> URL {
        let file = Self.scratch.appendingPathComponent("speech-" + UUID().uuidString)
        let script = """
        #!/bin/sh
        set -e
        printf '%s\\n' '{"type":"hello","version":"1"}'
        IFS= read -r req
        printf '%s\\n' '{"type":"ready","id":1}'
        \(body)
        while IFS= read -r req; do :; done
        """
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: ["error", "ready", "cancelled"])
    func onlyExplicitCancellationKeepsTheRecognizer(_ response: String) async throws {
        let file = try stubRecognizer("""
        IFS= read -r req
        printf '%s\\n' '{"type":"session_started","id":2}'
        IFS= read -r req
        printf '%s\\n' '{"type":"\(response)","id":3,"kind":"bad_session","message":"not reset"}'
        """)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = LocalGigaAMProvider(sidecarURL: file)
        do {
            try await provider.start(modelDir: Self.scratch)
            try await provider.beginSession(biasTerms: [])
            await provider.cancel()
            #expect(provider.usable == (response == "cancelled"))
        } catch {
            await provider.shutdown()
            throw error
        }
        await provider.shutdown()
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func unreadLargeDictionaryAllowsImmediateInteractionAndShutdown() async throws {
        let file = try stubRecognizer("exec /bin/sleep 6")
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = LocalGigaAMProvider(sidecarURL: file)
        do { try await provider.start(modelDir: Self.scratch) }
        catch { await provider.shutdown(); throw error }
        let start = ContinuousClock.now
        let pending = Task { try await provider.beginSession(biasTerms: [String(repeating: "я", count: 1_000_000)]) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ContinuousClock.now - start < .seconds(1))
        await provider.shutdown()
        await #expect(throws: (any Error).self) { try await pending.value }
        #expect(!provider.usable)
        #expect(ContinuousClock.now - start < .seconds(3))
    }
}

struct SpeechCommandTests {
    @Test(.timeLimit(.minutes(1)))
    func fullControlPipeHasAnAbsoluteDeadlineAndRejectsTheNextCommand() async throws {
        let pipe = Pipe()
        let channel = try SpeechCommandPipe(pipe.fileHandleForWriting)
        defer { try? pipe.fileHandleForReading.close() }
        let start = ContinuousClock.now
        await #expect(throws: SpeechCommandPipe.Failure.timeout) {
            try await channel.send(String(repeating: "x", count: 400_000), until: start.advanced(by: .milliseconds(80)))
        }
        #expect(ContinuousClock.now - start < .seconds(1))
        await #expect(throws: SpeechCommandPipe.Failure.closed) {
            try await channel.send("next", until: .now.advanced(by: .seconds(1)))
        }
    }
}
