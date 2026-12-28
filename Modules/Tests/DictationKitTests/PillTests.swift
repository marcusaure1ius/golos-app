import AppKit
import SwiftUI
import Testing
@testable import DictationKit

extension DictationCoordinatorTests {
    @MainActor @Test(arguments: [true, false])
    func inlineCaptureDoesNotAlsoPresentTheExternalShortcutPill(_ isDraft: Bool) async throws {
        let input = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector())
        if isDraft { input.draftDestination = { _ in } }
        else { input.transcriptCapture = { _ in } }
        var calls = [PillState?]()
        var started = false
        let observer = AppCoordinator.observeCapture(input, available: { true },
            start: { started = true }, stop: {}, present: { calls.append($0) })
        defer { observer.cancel() }
        input.handle(.toggleTriggered)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !started && ContinuousClock.now < deadline { await Task.yield() }
        #expect(started && !input.showsExternalPill)
        input.failCapture(.microphoneUnavailable)
        try await Task.sleep(for: .milliseconds(10))
        #expect(calls.isEmpty)
        input.cancelToIdle()
    }

    @MainActor @Test func pendingShortcutHintDisappearsAsSoonAsInlineCaptureStarts() async throws {
        let input = DictationCoordinator(provider: MockTranscriptionProvider(), injector: MockTextInjector())
        input.draftDestination = { _ in }
        var displayed: PillState?
        var hideCount = 0
        let observer = AppCoordinator.observeCapture(input, available: { true },
            start: { displayed = .preparing }, stop: {}, hintVisible: { displayed != nil },
            present: { state in
                #expect(state == nil)
                displayed = state
                hideCount += 1
            })
        defer { observer.cancel(); input.cancelToIdle() }
        input.handle(.toggleTriggered)
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while hideCount == 0 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(hideCount > 0 && displayed == nil)
    }

    @MainActor @Test func warmupFailureLinksToModelManagement() {
        let message = DictationFeature.modelLoadFailedMessage
        #expect(!message.isEmpty)
        #expect(DictationFeature.recoveryPage(for: message) == .models)
    }

    @MainActor @Test func togglePillAlwaysNamesTheActualShortcut() {
        let vm = PillViewModel(state: .recording(mode: .toggle))
        for shortcut in DictationModifier.allCases {
            vm.shortcut = shortcut
            #expect(vm.hint.contains(shortcut.title))
        }
        let error = TranscriptionError.selectedMicrophoneUnavailable.localizedDescription
        vm.state = .error(message: error)
        #expect(vm.hint == error)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_PILL_RENDER"] != nil))
    func pillStatesOnLightAndDarkBackgrounds() throws {
        let raw = try #require(ProcessInfo.processInfo.environment["GOLOS_PILL_RENDER"])
        let folder = URL(fileURLWithPath: raw, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let states: [(String, PillState)] = [
            ("hold", .recording(mode: .ptt)), ("toggle", .recording(mode: .toggle)), ("busy", .transcribing),
            ("microphone", .error(message: TranscriptionError.microphoneUnavailable.localizedDescription)),
            ("model", .preparing)
        ]
        for (name, state) in states {
            let vm = PillViewModel(state: state)
            vm.shortcut = .leftControl
            for i in 0..<50 { vm.appendLevel(Float(abs(sin(0.3 * Double(i)))) * 0.06) }
            for scheme in [ColorScheme.light, .dark] {
                let content = PillView(vm: vm).background(scheme == .light ? Color.white : Color(white: 0.07))
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 2
                let image = try #require(renderer.cgImage)
                #expect(image.width == 800 && image.height == 192)
                let bytes = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try bytes.write(to: folder.appendingPathComponent(name + (scheme == .light ? "-light.png" : "-dark.png")))
            }
        }
    }
}
