import AVFoundation
import Foundation
import Testing
@testable import DictationKit

struct MicrophoneConversionTests {
    // Exercise the same continuation behavior as an AVAudioEngine tap without
    // opening an input device or consulting any system permissions.
    @MainActor @Test(arguments: [16_000, 44_100, 48_000])
    func consecutiveInputBuffersPreserveTheDurationAndLevel(_ rate: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                channels: rate == 48_000 ? 2 : 1))
        let target = AudioCapture.targetFormat
        let converter = try #require(AVAudioConverter(from: format, to: target))
        let total = rate * 2
        var output = Data()
        var blocks = 0
        var spotLevels: [Float] = []
        for offset in stride(from: 0, to: total, by: 4096) {
            let count = min(4096, total - offset)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            let channels = try #require(buffer.floatChannelData)
            for i in 0..<count {
                let sample = Float(0.5 * sin(440 * 2 * Double.pi * Double(i + offset) / Double(rate)))
                for channel in 0..<Int(format.channelCount) { channels[channel][i] = sample }
            }
            if let (bytes, rms) = AudioCapture.convert(buffer, with: converter) {
                output.append(bytes)
                blocks += 1
                spotLevels.append(rms)
            }
        }
        #expect(blocks == (total + 4095) / 4096)
        // 16 kHz, one channel, two bytes/sample, allowing priming latency.
        #expect((63_000...64_000).contains(output.count))
        #expect(!spotLevels.isEmpty && spotLevels.allSatisfy { (0.31...0.40).contains($0) })
    }
}

extension DictationCoordinatorTests {
    @Test func emptyDeviceIsDifferentFromSilentSamplesAlreadyDelivered() {
        let noSignal = PendingMicrophoneAudio()
        #expect(!noSignal.submit { (Data(), 0) })
        #expect(noSignal.take(final: true) == nil)
        let silent = PendingMicrophoneAudio()
        #expect(silent.submit { (Data(count: 400), 0) })
        #expect(silent.take()?.0.count == 400)
        #expect(silent.take(final: true)?.0.isEmpty == true)
    }

    @MainActor @Test(arguments: [true, false])
    func stopBeforeQueuedInputStillConsumesTheTailOrFailsClosed(_ failed: Bool) async throws {
        let queue = PendingMicrophoneAudio()
        let provider = MockTranscriptionProvider()
        let injector = MockTextInjector()
        let input = DictationCoordinator(provider: provider, injector: injector, minSessionMs: 0)
        var result: String?
        input.draftDestination = { result = $0 }
        input.handle(.toggleTriggered)
        let ticket = input.session
        input.stopAndDrain = { id in
            #expect(id == ticket)
            return queue.take(final: true)?.0
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if case .recording = input.state { break }
            await Task.yield()
        }
        guard case .recording = input.state else { Issue.record("Unable to start draft"); return }
        input.receiveInput(Data(count: 256), session: ticket)
        #expect(queue.submit { (Data(count: 1024), 0.2) })
        #expect(!queue.submit { failed ? nil : (Data(count: 256), 0.1) })
        // The first scheduled drain hasn't run when the user presses Stop.
        input.handle(.toggleTriggered)
        if failed {
            #expect(input.state == .error(message: TranscriptionError.microphoneUnavailable.localizedDescription))
            #expect(result == nil && provider.flushOrder.isEmpty && provider.feedBytes == 256)
        } else {
            #expect(await Self.waitForStateIdle(input))
            #expect(result == "тест" && provider.feedBytes == 1536)
            #expect(provider.flushOrder == ["flush", "finalize"])
        }
        #expect(queue.take()?.0.isEmpty == true)
        #expect(!queue.submit { (Data(count: 88), 0.2) })
        #expect(injector.injected.isEmpty)
    }

    @MainActor @Test func lateFramesAndInputFailuresBelongOnlyToTheirOriginalUtterance() async throws {
        let provider = MockTranscriptionProvider()
        let consumer = MockTextInjector()
        let input = DictationCoordinator(provider: provider, injector: consumer, minSessionMs: 0)
        var draft: String?
        input.draftDestination = { draft = $0 }
        input.handle(.toggleTriggered)
        let old = input.session
        input.cancelToIdle()
        input.handle(.toggleTriggered)
        let latest = input.session
        input.receiveInput(Data(count: 1024), session: old)
        input.receiveInput(nil, session: old)
        input.receiveInput(Data(count: 256), session: latest)
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < end {
            if case .recording = input.state { break }
            await Task.yield()
        }
        #expect(provider.feedBytes == 256)
        input.receiveInput(nil, session: latest)
        input.receiveInput(Data(count: 512), session: latest)
        #expect(input.state == .error(message: TranscriptionError.microphoneUnavailable.localizedDescription))
        #expect(provider.feedBytes == 256 && provider.flushOrder.isEmpty)
        #expect(draft == nil && consumer.injected.isEmpty)
    }
}
