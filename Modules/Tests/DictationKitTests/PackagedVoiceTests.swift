import AVFAudio
import Foundation
import Testing
@testable import DictationKit

// Run only with an explicitly selected sidecar, model and two synthetic
// 16 kHz mono fixtures. This test must never start the microphone or injector.
extension DictationCoordinatorTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_DICTATION_E2E_BIN"] != nil))
    @MainActor func packagedDictationRecognisesTwoPhrasesAndDiscardsCancelledAudio() async throws {
        let env = ProcessInfo.processInfo.environment
        let binary = URL(fileURLWithPath: try #require(env["GOLOS_DICTATION_E2E_BIN"]))
        let folder = URL(fileURLWithPath: try #require(env["GOLOS_DICTATION_E2E_MODEL"]))
        let synthetic = URL(fileURLWithPath: try #require(env["GOLOS_DICTATION_E2E_SYNTHETIC"]))
        let verified = await GigaAMInstallation(primary: folder).verifiedDirectory()
        try #require(verified == folder)
        let a = try pcmFixture(synthetic.appendingPathComponent("mic.wav"))
        let b = try pcmFixture(synthetic.appendingPathComponent("system.wav"))
        let provider = LocalGigaAMProvider(sidecarURL: binary)
        do {
            try await provider.start(modelDir: folder)
            try #require(provider.usable)
            let first = try await transcribe(a, with: provider, required: ["пятниц", "мария", "четверг"])
            #expect(!first.contains("отчёт"))

            // End immediately before, at, and just after a 100 ms FIFO block.
            // The reader must not wait for the next utterance to fill it.
            for bytes in [2, 3198, 3200, 3202, a.count] {
                try await provider.beginSession(biasTerms: [])
                try provider.feed(samples: Data(a.prefix(bytes)))
                await provider.cancel()
                try #require(provider.usable)
            }

            let second = try await transcribe(b, with: provider, required: ["договорил", "команд", "документ"])
            #expect(!second.contains("мария") && !second.contains("пятниц"))
            try await verifyMicrophoneToDraft(a, with: provider)
        } catch {
            await provider.shutdown()
            throw error
        }
        await provider.shutdown()
        #expect(!provider.usable)
    }

    /// Simulate stereo float buffers from a 48 kHz microphone. Keep the
    /// audio tap, language correction and draft path in this end-to-end test.
    @MainActor private func verifyMicrophoneToDraft(_ data: Data, with provider: LocalGigaAMProvider) async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let converter = try #require(AVAudioConverter(from: format, to: AudioCapture.targetFormat))
        let clipboard = MockTextInjector()
        let capture = DictationCoordinator(provider: provider, injector: clipboard, minSessionMs: 0)
        var result: String?
        try #require(capture.reserveDraft { result = $0 })
        capture.handle(.toggleTriggered)
        let total = data.count / 2 * 3
        let signal = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let token = capture.session
        let queue = PendingMicrophoneAudio()
        capture.stopAndDrain = { id in
            guard id == token else { return nil }
            return queue.take(final: true)?.0
        }
        for offset in stride(from: 0, to: total, by: 4096) {
            let length = min(4096, total - offset)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
            buffer.frameLength = AVAudioFrameCount(length)
            let channels = try #require(buffer.floatChannelData)
            for i in 0..<length {
                channels[0][i] = Float(signal[(offset + i) / 3]) / 32768
                channels[1][i] = channels[0][i]
            }
            let frame = try #require(AudioCapture.convert(buffer, with: converter))
            _ = queue.submit { frame }
            // The last second remains queued until Stop, including the
            // final word used by the assertion below.
            if total - offset > 48_000 {
                capture.receiveInput(queue.take()?.0, session: token)
            }
            await Task.yield()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            if case .recording = capture.state { break }
            try await Task.sleep(for: .milliseconds(4))
        }
        guard case .recording = capture.state else { Issue.record("Microphone session did not start"); return }
        capture.handle(.toggleTriggered)
        #expect(await Self.waitForStateIdle(capture, timeout: 10))
        let text = try #require(result?.lowercased())
        #expect(text.contains("мария") && text.contains("четверг") && text.contains("пятниц"))
        #expect(!text.contains("документ"))
        #expect(clipboard.injected.isEmpty)
    }

    private func pcmFixture(_ url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        try #require(file.length > 0 && file.length <= 320_000)
        try #require(file.processingFormat.channelCount == 1 && file.processingFormat.sampleRate == 16_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Data(bytes: try #require(buffer.int16ChannelData)[0], count: Int(buffer.frameLength) * 2)
    }

    @MainActor private func transcribe(_ data: Data, with provider: LocalGigaAMProvider,
                                       required: [String]) async throws -> String {
        provider.resetSampleCounter()
        try await provider.beginSession(biasTerms: [])
        for offset in stride(from: 0, to: data.count, by: 2048) {
            try provider.feed(samples: data.subdata(in: offset..<min(offset + 2048, data.count)))
        }
        try await provider.flushSamples()
        let result = try await provider.finalize()
        let text = result.text.lowercased()
        #expect(required.allSatisfy { text.contains($0) })
        #expect(result.durationMs > 0)
        return text
    }
}
