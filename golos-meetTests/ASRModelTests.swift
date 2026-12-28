import Testing
import Foundation
import DictationKit
@testable import golos_meet

@MainActor
@Suite struct ASRModelTests {
    @Test func speedMapsToGigaamDir() {
        #expect(ASRModelChoice.speed.engine == .gigaam)
        #expect(ASRModelChoice.speed.modelPath.lastPathComponent == "gigaam-v3")
    }

    @Test func qualityMapsToWhisperBin() {
        #expect(ASRModelChoice.quality.engine == .whisper)
        #expect(ASRModelChoice.quality.modelPath.lastPathComponent == "ggml-large-v3.bin")
    }

    @Test func isolatedTestsNeverReadTheOldApplicationInstallation() {
        #expect(SpeechModels.gigaAM.previous == nil)
        #expect(SpeechModels.gigaAM.primary == AppPaths.modelDir("gigaam-v3"))
    }

    @Test func choosingATruncatedModelKeepsCurrentPreference() throws {
        let id = "test-whisper-\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: id))
        defer { prefs.removePersistentDomain(forName: id) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(id).bin")
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data("lmgg".utf8).write(to: temp)
        prefs.set("/existing.bin", forKey: "speech.whisperLargeV3Path")
        #expect(!SpeechModels.selectWhisper(temp, in: prefs))
        #expect(SpeechModels.customWhisper(in: prefs)?.path == "/existing.bin")
        #expect(SpeechModels.selectWhisper(nil, in: prefs))
        #expect(SpeechModels.customWhisper(in: prefs) == nil)
    }

    @Test func bothRecognitionPreferencesRejectDamagedLocalFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("damaged.bin")
        try Data("abc".utf8).write(to: binary)
        try Data("abc".utf8).write(to: root.appendingPathComponent("model.onnx"))
        for choice in ASRModelChoice.allCases {
            let selected = await SpeechModels.verifiedPreferred(choice, gigaAM: .init(primary: root), whisper: binary)
            #expect(selected == nil)
        }
    }

    @Test func onlyInstalledRecognisersCanBeActive() {
        #expect(SpeechModels.active(.speed, in: [.quality]) == .quality)
        #expect(SpeechModels.active(.quality, in: [.speed]) == .speed)
        #expect(SpeechModels.active(.quality, in: [.speed, .quality]) == .quality)
        #expect(SpeechModels.active(.speed, in: [.speed, .quality]) == .speed)
        #expect(SpeechModels.active(.quality, in: []) == nil)
        #expect(SpeechModels.active(.speed, in: []) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func deadMeetingRecognizerCanBeReopenedWithoutWaitingForOldTimers() async throws {
        let engine = LocalASR(sidecarURL: URL(fileURLWithPath: "/usr/bin/false"),
                              engine: .gigaam, modelPath: FileManager.default.temporaryDirectory)
        for _ in 0..<3 {
            let start = ContinuousClock.now
            await #expect(throws: ASRError.sidecarNotRunning) { try await engine.start() }
            await engine.shutdown()
            #expect(ContinuousClock.now - start < .seconds(3))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func meetingCancellationReturnsBeforeTheLongFileDeadline() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stub = folder.appendingPathComponent("test-recogniser")
        let script = """
        #!/bin/sh
        set -e
        printf '%s\\n' '{"type":"hello","version":"1"}'
        IFS= read -r req
        printf '%s\\n' '{"type":"ready","id":1}'
        IFS= read -r req
        : > "$0.started"
        exec /bin/sleep 6
        """
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let engine = LocalASR(sidecarURL: stub, engine: .gigaam, modelPath: folder)
        do {
            try await engine.start()
            // MainActor also renders documents in parallel tests. Measure the
            // full request, cancellation and shutdown independently of that UI.
            let marker = stub.appendingPathExtension("started")
            let observed = try await Task.detached {
                let started = ContinuousClock.now
                let pending = Task { try await engine.transcribe(fileURL: folder.appendingPathComponent("synthetic.wav")) }
                defer { pending.cancel() }
                while !FileManager.default.fileExists(atPath: marker.path),
                      ContinuousClock.now - started < .seconds(3) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let received = FileManager.default.fileExists(atPath: marker.path)
                pending.cancel()
                let cancelled: Bool
                do {
                    _ = try await pending.value
                    cancelled = false
                } catch is CancellationError {
                    cancelled = true
                }
                await engine.shutdown()
                return (received: received, cancelled: cancelled, elapsed: ContinuousClock.now - started)
            }.value
            #expect(observed.received)
            #expect(observed.cancelled)
            #expect(observed.elapsed < .seconds(3))
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    @Test func loadEncodesKind() throws {
        let data = try JSONEncoder().encode(SidecarRequest.load(id: 1, modelPath: "/m", kind: .whisper))
        let s = String(data: data, encoding: .utf8)!
        #expect(s.contains("\"kind\":\"whisper\""))
        #expect(s.contains("\"model_path\":\"\\/m\"") || s.contains("\"model_path\":\"/m\""))
    }
}
