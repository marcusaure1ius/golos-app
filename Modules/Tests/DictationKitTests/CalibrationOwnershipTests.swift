import Foundation
import Testing
@testable import DictationKit

extension DictationCoordinatorTests {
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func closingCalibrationCancelsItsCaptureAndReleasesTheRoute(_ beforeStart: Bool) async throws {
        let provider = MockTranscriptionProvider()
        let injector = MockTextInjector()
        let voice = DictationCoordinator(provider: provider, injector: injector, minSessionMs: 0)
        let session = CalibrationSession(phrases: ["Пример"])
        session.begin(coordinator: voice)
        session.toggleRecord()
        if !beforeStart {
            try await waitUntilRecording(voice)
        }
        session.cancel()
        #expect(voice.state == .idle)
        #expect(voice.transcriptCapture == nil)
        #expect(!session.isRecording && session.phase == .intro)
        await Task.yield()
        // A PTT release from a device must not turn training audio into a paste.
        #expect(voice.state == .idle)
        #expect(injector.injected.isEmpty && voice.lastOutcome == nil)
    }

    @MainActor @Test
    func calibrationNeverStealsAnExistingDraftOrCancelsSomeoneElsesCapture() async throws {
        let voice = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector(), minSessionMs: 0)
        voice.draftDestination = { _ in }
        voice.handle(.toggleTriggered)
        try await waitUntilRecording(voice)
        let session = CalibrationSession(phrases: ["Пример"])
        session.begin(coordinator: voice)
        #expect(session.phase == .intro && voice.transcriptCapture == nil)
        session.cancel()
        if case .recording = voice.state {} else { Issue.record("Lost the active draft") }
        #expect(voice.draftDestination != nil)
        voice.cancelToIdle()
    }

    @MainActor @Test
    func unfinishedMicrophonePromptReservesTheDraftBeforeCalibrationCanStart() async throws {
        let voice = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector(), minSessionMs: 0)
        var draft = ""
        try #require(voice.reserveDraft { draft = $0 })
        let session = CalibrationSession(phrases: ["Пример"])
        session.begin(coordinator: voice)
        #expect(voice.state == .idle && session.phase == .intro)
        #expect(!voice.reserveDraft { _ in Issue.record("Second draft took ownership") })
        #expect(voice.transcriptCapture == nil)
        // Simulate the user granting access after the competing sheet has closed.
        session.cancel()
        voice.handle(.toggleTriggered)
        try await waitUntilRecording(voice)
        voice.handle(.toggleTriggered)
        let end = ContinuousClock.now.advanced(by: .seconds(1))
        while voice.state != .idle && ContinuousClock.now < end { await Task.yield() }
        #expect(draft == "тест" && session.phase == .intro)
    }

    @MainActor @Test
    func endingCalibrationEarlyCannotDiscardAnActiveUtterance() async throws {
        let voice = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector(), minSessionMs: 0)
        let session = CalibrationSession(phrases: ["Пример"])
        session.begin(coordinator: voice)
        session.toggleRecord()
        try await waitUntilRecording(voice)
        session.finishEarly()
        #expect(session.phase == .recording && voice.transcriptCapture != nil)
        session.cancel()
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func microphoneFailureShowsThePillWithoutAPreviousRecording() async throws {
        let voice = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector())
        var states = [PillState?]()
        let observer = AppCoordinator.observeCapture(voice, available: { true },
            start: { throw TranscriptionError.microphoneUnavailable }, stop: {}, present: { states.append($0) })
        defer { observer.cancel() }
        voice.handle(.pttPressed)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while states.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        let error = TranscriptionError.microphoneUnavailable.localizedDescription
        #expect(states == [.error(message: error)])
        #expect(voice.state == .error(message: error))
        voice.cancelToIdle()
        while states.count < 2 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(states == [.error(message: error), nil])
    }

    @MainActor @Test
    func captureKeepsItsOriginalRecipientIfThePanelDisappears() async throws {
        let injector = MockTextInjector()
        let voice = DictationCoordinator(provider: MockTranscriptionProvider(), injector: injector, minSessionMs: 0)
        var calibrationText = ""
        voice.transcriptCapture = { calibrationText = $0 }
        voice.handle(.toggleTriggered)
        try await waitUntilRecording(voice)
        voice.transcriptCapture = nil
        voice.handle(.toggleTriggered)
        let end = ContinuousClock.now.advanced(by: .seconds(1))
        while voice.state != .idle && ContinuousClock.now < end { await Task.yield() }
        #expect(calibrationText == "тест")
        #expect(injector.injected.isEmpty && voice.lastOutcome == nil)
    }

    @MainActor private func waitUntilRecording(_ voice: DictationCoordinator) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(1))
        repeat {
            if case .recording = voice.state { return }
            await Task.yield()
        } while ContinuousClock.now < end
        Issue.record("Never entered recording")
    }
}
