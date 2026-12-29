import Foundation
import CoreGraphics
import IOKit.hidsystem
import Testing
@testable import DictationKit

extension DictationCoordinatorTests {
    @MainActor @Test func editingAShortcutInATestProfileLeavesTheOtherProfileUntouched() throws {
        let domains = ["simulated", "test"].map { "golos-prefs-" + $0 + "-" + UUID().uuidString }
        let a = try #require(UserDefaults(suiteName: domains[0]))
        let b = try #require(UserDefaults(suiteName: domains[1]))
        defer {
            a.removePersistentDomain(forName: domains[0])
            b.removePersistentDomain(forName: domains[1])
        }
        a.set(61, forKey: "hotkey.keycode")
        b.set(60, forKey: "hotkey.keycode")
        let other = DictationFeature(preferences: a)
        let test = DictationFeature(preferences: b)
        #expect(other.appSettings.hotkeyKeycode == 61 && test.appSettings.hotkeyKeycode == 60)
        test.appSettings.hotkeyKeycode = 59
        test.appSettings.deviceUid = "test-device"
        #expect(b.integer(forKey: "hotkey.keycode") == 59)
        #expect(a.integer(forKey: "hotkey.keycode") == 61)
        #expect(a.object(forKey: "audio.deviceUid") == nil)
        #expect(DictationFeature(preferences: b).appSettings.deviceUid == "test-device")
        #expect(other.appSettings.hotkeyKeycode == 61 && other.appSettings.deviceUid.isEmpty)
    }

    @MainActor @Test func openingPreferencesDoesNotActivateTheMicrophoneOrTheGlobalShortcut() throws {
        let suite = "golos-prefs-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let feature = DictationFeature(preferences: defaults)
        feature.configure(testDirectory: Self.scratch)
        let controller = try #require(feature.preferencesCoordinator())
        #expect(!controller.didStart && !controller.globalShortcutEnabled)
        #expect(controller.hotkeys == nil && !controller.provider.usable)
        #expect(controller === feature.preferencesCoordinator())
        // A QA profile cannot turn on hardware or persist the normal preference.
        feature.setGlobalShortcut(true)
        #expect(!feature.globalShortcutEnabled && !DictationFeature.shortcutWasRequested(in: defaults))
        #expect(!controller.didStart && !controller.provider.usable)
    }
}

struct GlobalShortcutTests {
    @MainActor @Test func holdingBothSidesNeverTriggersASoloShortcut() {
        let pairs: [(Int64, Int64, CGEventFlags, UInt64)] = [
            (0x3D, 0x3A, .maskAlternate, UInt64(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)),
            (0x3C, 0x38, .maskShift, UInt64(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK)),
            (0x3E, 0x3B, .maskControl, UInt64(NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK)),
            (0x36, 0x37, .maskCommand, UInt64(NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)),
        ]
        for (right, left, type, mask) in pairs {
            let flags = CGEventFlags(rawValue: type.rawValue | mask)
            #expect(!HotkeyManager.isSolo(right, flags: flags))
            #expect(!HotkeyManager.isSolo(left, flags: flags))
        }
    }

    @Test func eventTapInterruptionCancelsAHoldEvenWhenKeyUpIsLost() {
        var events: [HotkeyEvent] = []
        var pattern = HotkeyPatternDetector(holdThresholdMs: 200, doubleTapWindowMs: 300) { events.append($0) }
        pattern.onKeyDown(timeMs: 5)
        pattern.tick(timeMs: 210)
        pattern.interrupt()
        pattern.interrupt()
        pattern.tick(timeMs: 600)
        #expect(!pattern.isHolding && events == [.pttPressed, .pttCancelled])
        pattern.onKeyDown(timeMs: 700)
        pattern.tick(timeMs: 950)
        pattern.onKeyUp(timeMs: 1200)
        #expect(events == [.pttPressed, .pttCancelled, .pttPressed, .pttReleased])
    }

    @MainActor @Test func openingTheOldPreferencesIsNotPermissionForGlobalShortcuts() throws {
        let id = "test-key-upgrade-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        defaults.set(true, forKey: "voice.enabled")
        #expect(!DictationFeature.shortcutWasRequested(in: defaults))
        defaults.set(true, forKey: "voice.globalShortcut")
        #expect(DictationFeature.shortcutWasRequested(in: defaults))
        defaults.set(false, forKey: "voice.globalShortcut")
        #expect(!DictationFeature.shortcutWasRequested(in: defaults))
    }

    @Test func regularKeyboardShortcutsAreNeitherHoldsNorDoubleTaps() {
        var events: [HotkeyEvent] = []
        var d = HotkeyPatternDetector(holdThresholdMs: 200, doubleTapWindowMs: 300) { events.append($0) }

        // Two ordinary shortcuts in quick succession.
        d.onKeyDown(timeMs: 0, keyCount: 40)
        d.onKeyUp(timeMs: 50, keyCount: 41)
        d.onKeyDown(timeMs: 70, keyCount: 41)
        d.onKeyUp(timeMs: 100, keyCount: 42)

        // A non-modifier key between taps also interrupts the pattern.
        d.onKeyDown(timeMs: 140, keyCount: 42)
        d.onKeyUp(timeMs: 170, keyCount: 42)
        d.onKeyDown(timeMs: 210, keyCount: 43)
        d.onKeyUp(timeMs: 240, keyCount: 43)

        // Holding the modifier while typing must not record.
        d.onKeyDown(timeMs: 300, keyCount: 43)
        d.tick(timeMs: 520, keyCount: 44)
        d.onKeyUp(timeMs: 750, keyCount: 44)
        #expect(events.isEmpty)

        // Clean double tap is still detected.
        d.onKeyDown(timeMs: 800, keyCount: 44)
        d.onKeyUp(timeMs: 850, keyCount: 44)
        d.onKeyDown(timeMs: 900, keyCount: 44)
        d.onKeyUp(timeMs: 920, keyCount: 44)
        #expect(events == [.toggleTriggered])
    }

    @MainActor @Test func interruptedHoldNeverFinishesOrInjectsAudio() {
        #expect(!HotkeyManager.isSolo(0x3D, flags: [.maskAlternate, .maskCommand]))
        #expect(!HotkeyManager.isSolo(0x3D, flags: [.maskAlternate, .maskSecondaryFn]))
        #expect(HotkeyManager.isSolo(0x3D, flags: [.maskAlternate, .maskAlphaShift]))
        var events: [HotkeyEvent] = []
        var d = HotkeyPatternDetector(holdThresholdMs: 200, doubleTapWindowMs: 300) { events.append($0) }
        d.onKeyDown(timeMs: 1, keyCount: .max)
        d.tick(timeMs: 250, keyCount: .max)
        d.tick(timeMs: 270, keyCount: 0)
        d.onKeyUp(timeMs: 430, keyCount: 0)
        #expect(events == [.pttPressed, .pttCancelled])
        let provider = MockTranscriptionProvider()
        let injector = MockTextInjector()
        let input = DictationCoordinator(provider: provider, injector: injector)
        for event in events { input.handle(event) }
        #expect(input.state == .idle && provider.flushOrder.isEmpty && injector.injected.isEmpty)
    }

    @MainActor @Test func escapeInHostClosesOnlyTheRecorderAfterAnInvalidKey() {
        let capture = HotkeyCaptureModel()
        capture.start(pausing: nil)
        defer { capture.stop() }
        capture.receive(0, flags: [])
        #expect(capture.notice != nil)
        #expect(DictationPreferences.cancelShortcutCapture())
        #expect(!capture.isCapturing && capture.captured == nil && capture.notice == nil)
        #expect(!DictationPreferences.cancelShortcutCapture())
    }

    @MainActor @Test func everyMenuEntryMapsToACapturableModifierOnOneSideOnly() throws {
        let flags: [Int: CGEventFlags] = [
            58: .maskAlternate, 61: .maskAlternate, 59: .maskControl, 62: .maskControl,
            56: .maskShift, 60: .maskShift, 55: .maskCommand, 54: .maskCommand,
        ]
        let options = DictationModifier.allCases
        #expect(Set(options.map(\.rawValue)) == Set(flags.keys))
        #expect(Set(options.map(\.title)).count == 8)
        for option in options {
            let key = option.rawValue
            let input = HotkeyCaptureModel()
            input.isCapturing = true
            input.receive(key, flags: try #require(flags[key]))
            #expect(input.captured == key && !input.isCapturing)
            #expect(option.title.hasSuffix([61,62,60,54].contains(key) ? "справа" : "слева"))
        }
    }

    @MainActor @Test func importingAnOldBindingDoesNotEnableDictationOrReplaceCurrentPreferences() throws {
        let suite = "golos-legacy-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(500, forKey: "hotkey.holdMs")
        DictationFeature.importLegacyPreferences(into: defaults, from: [
            "hotkey.keycode": 0x3A, "hotkey.holdMs": 200, "voice.enabled": true, "other": 4,
        ])
        #expect(defaults.integer(forKey: "hotkey.keycode") == 0x3A)
        #expect(defaults.integer(forKey: "hotkey.holdMs") == 500)
        #expect(defaults.object(forKey: "voice.enabled") == nil && defaults.object(forKey: "other") == nil)
        defaults.set(70000, forKey: "hotkey.keycode")
        DictationFeature.importLegacyPreferences(into: defaults, from: [:])
        #expect(defaults.object(forKey: "hotkey.keycode") == nil)
    }

    @MainActor @Test func releasingOneModifierWhileHoldingItsTwinDoesNotLatchTheFirst() {
        let leftOnly = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
        let rightOnly = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        #expect(!HotkeyManager.pressed(0x3D, flags: leftOnly))
        #expect(HotkeyManager.pressed(0x3D, flags: rightOnly))
        #expect(!HotkeyManager.pressed(0x3A, flags: rightOnly))
        #expect(HotkeyManager.pressed(0x3A, flags: leftOnly))
        #expect(HotkeyManager.pressed(0x3D, flags: .maskAlternate))
        #expect(!HotkeyManager.pressed(0x3D, flags: []))
        #expect(!HotkeyManager.pressed(0, flags: .maskAlternate))
    }

    @MainActor @Test func captureRejectsLettersAndReleasesAndEscapeDoesNotSave() {
        let input = HotkeyCaptureModel()
        input.isCapturing = true
        input.receive(0, flags: [])
        #expect(input.captured == nil && input.isCapturing && input.notice != nil)
        input.receive(0x3D, flags: [])
        #expect(input.captured == nil && input.isCapturing)
        input.receive(53, flags: [])
        #expect(!input.isCapturing && input.captured == nil)
        input.isCapturing = true
        input.receive(0x3A, flags: .maskAlternate)
        #expect(input.captured == 0x3A && !input.isCapturing)
    }

    @Test func resetDropsPendingHoldsAndHalfOfADoubleTap() {
        var emitted = [HotkeyEvent]()
        var d = HotkeyPatternDetector(holdThresholdMs: 200, doubleTapWindowMs: 300) { emitted.append($0) }
        d.onKeyDown(timeMs: 10)
        d.reset()
        d.tick(timeMs: 250)
        d.onKeyUp(timeMs: 260)
        d.onKeyDown(timeMs: 290)
        d.onKeyUp(timeMs: 310)
        d.reset()
        d.onKeyDown(timeMs: 340)
        d.onKeyUp(timeMs: 370)
        #expect(emitted.isEmpty)
    }
}
