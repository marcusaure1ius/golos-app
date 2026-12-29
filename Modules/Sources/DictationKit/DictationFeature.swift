import SwiftUI
import AppKit
import Combine
import AVFoundation

@MainActor public final class DictationFeature: ObservableObject {
    public static let missingModelMessage = "Установи GigaAM в разделе «Модели»."
    static let modelLoadFailedMessage = TranscriptionError.modelLoadFailed("").localizedDescription
    public enum RecoveryPage { case dictation, models, microphone }
    public static func recoveryPage(for message: String) -> RecoveryPage {
        switch message {
        case missingModelMessage, modelLoadFailedMessage: .models
        case TranscriptionError.selectedMicrophoneUnavailable.localizedDescription,
             TranscriptionError.microphoneUnavailable.localizedDescription: .microphone
        default: .dictation
        }
    }
    private static var instance: DictationFeature?

    /// Bind @AppStorage before constructing any of the dictation panes.
    /// A standalone module test never inherits the host's preferences.
    public static func usePreferences(_ preferences: UserDefaults) {
        if let instance { precondition(instance.preferences === preferences); return }
        instance = DictationFeature(preferences: preferences)
    }

    public static var shared: DictationFeature {
        if let instance { return instance }
        guard let preferences = UserDefaults(suiteName: "golos.dictation.isolated." + UUID().uuidString) else {
            preconditionFailure("Cannot isolate dictation preferences")
        }
        let feature = DictationFeature(preferences: preferences)
        instance = feature
        return feature
    }
    public let models = SpeechModelInstaller()

    func warmInstalledModel() async {
        guard !isolated, !busy, let coordinator, coordinator.didStart else { return }
        await coordinator.warmupModelIfAvailable()
    }
    @Published private(set) var globalShortcutEnabled = false
    private let preferences: UserDefaults
    let appSettings: AppSettings
    init(preferences: UserDefaults) {
        self.preferences = preferences
        appSettings = AppSettings(preferences: preferences)
    }
    // Older builds wrote voice.enabled when the user merely opened settings
    // or dictated a draft. Only the dedicated switch can opt into a system hook.
    private static let globalShortcutKey = "voice.globalShortcut"
    static func shortcutWasRequested(in defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: globalShortcutKey) as? Bool) == true
    }
    private let legacyID = "com.golos-app.golos"
    private var coordinator: AppCoordinator?
    private var isolated = false
    private var configured = false
    private var busy = false
    private var conflictObserver: AnyCancellable?
    private var observer: AnyCancellable?
    private var waveform: AnyCancellable?
    private var completion: ((String) -> Void)?
    private var owner: UUID?
    private var legacyRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: legacyID).contains { !$0.isTerminated }
    }
    public func configure(testDirectory: URL? = nil, speechModel: GigaAMInstallation? = nil) {
        guard !configured else { return }
        configured = true
        isolated = testDirectory != nil
        AppPaths.isolated = testDirectory
        if let testDirectory {
            models.installation = GigaAMInstallation(primary: testDirectory.appendingPathComponent("models/gigaam-v3"))
        } else {
            models.installation = speechModel ?? .init(primary: AppPaths.modelDir(ModelDescriptor.gigaam.id))
        }
        guard !isolated else { return }
        globalShortcutEnabled = Self.shortcutWasRequested(in: preferences)
        if globalShortcutEnabled && !legacyRunning { _ = enable() }
    }

    static func importLegacyPreferences(into defaults: UserDefaults, from old: [String: Any]) {
        let keys = ["hotkey.holdMs", "hotkey.doubleTapMs", "hotkey.keycode", "audio.deviceUid",
                    "audio.noiseReduction", "ui.startSound", "ui.notifications"]
        for key in keys where defaults.object(forKey: key) == nil {
            if let value = old[key] { defaults.set(value, forKey: key) }
        }
        if let code = defaults.object(forKey: "hotkey.keycode") as? Int,
           HotkeyManager.modifierFlag(forKeycode: Int64(code)) == nil {
            defaults.removeObject(forKey: "hotkey.keycode")
        }
    }

    /// Browsing settings must not launch ASR, start audio or install an event tap.
    func preferencesCoordinator() -> AppCoordinator? {
        guard configured, !busy, isolated || !legacyRunning else { return nil }
        if let coordinator { return coordinator }
        if !isolated {
            Self.importLegacyPreferences(into: preferences, from: preferences.persistentDomain(forName: legacyID) ?? [:])
        }
        let coordinator = AppCoordinator(modelManager: models)
        self.coordinator = coordinator
        return coordinator
    }

    func setGlobalShortcut(_ enabled: Bool) {
        guard configured, !isolated, globalShortcutEnabled != enabled else { return }
        if enabled {
            guard let c = enable() else { return }
            c.setGlobalShortcut(true)
        } else {
            coordinator?.setGlobalShortcut(false)
        }
        globalShortcutEnabled = enabled
        preferences.set(enabled, forKey: Self.globalShortcutKey)
    }

    private func enable() -> AppCoordinator? {
        guard !isolated, let c = preferencesCoordinator() else { return nil }
        if c.didStart { return c }
        c.available = { [weak self] in
            guard let self else { return false }
            return !self.busy && !self.legacyRunning
        }
        conflictObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .receive(on: RunLoop.main).sink { [weak self, weak c] _ in
                guard let self, self.legacyRunning, let c else { return }
                c.monitoring = false
                c.audio.stop()
                if self.owner != nil { self.complete("Запущена отдельная копия «Голоса».") }
                if c.dictation.state != .idle { c.dictation.cancelToIdle() }
            }
        observer = c.dictation.$state.sink { [weak self] phase in
            switch phase {
            case .idle: self?.complete("")
            case .error(let message): self?.complete(message)
            default: break
            }
        }
        c.start(globalShortcut: globalShortcutEnabled)
        return c
    }
    private func complete(_ message: String) {
        let done = completion
        completion = nil
        coordinator?.dictation.draftDestination = nil
        waveform = nil
        owner = nil
        done?(message)
    }
    public func meetingBusy(_ value: Bool) {
        busy = value
        if value, let c = coordinator {
            c.monitoring = false
            c.audio.stop()
            if owner != nil { complete("Идёт запись встречи.") }
            if c.dictation.state != .idle { c.dictation.cancelToIdle() }
        }
    }
    public var isCapturingOrTranscribing: Bool {
        guard let coordinator else { return owner != nil }
        return owner != nil || coordinator.monitoring || coordinator.dictation.state != .idle
    }
    public func terminate() {
        models.cancel()
        coordinator?.setGlobalShortcut(false)
        meetingBusy(true)
        if let c = coordinator { Task { await c.provider.shutdown() } }
    }
    public var openPreferences: (() -> Void)?
    public func settings() { openPreferences?() }
    public func setup() { settings() }
    var isIsolated: Bool { isolated }
    func prepareCalibration(_ coordinator: DictationCoordinator) async -> String? {
        guard owner == nil, let app = enable(), app.dictation === coordinator,
              coordinator.state == .idle, coordinator.transcriptCapture == nil else {
            return "Заверши текущую запись перед калибровкой."
        }
        app.hideShortcutHint()
        guard models.installed else { return Self.missingModelMessage }
        if Permissions.microphoneStatus() == .notDetermined {
            await withCheckedContinuation { continuation in
                Permissions.requestMicrophone { _ in continuation.resume() }
            }
        }
        guard !Task.isCancelled, Permissions.microphoneStatus() == .authorized else {
            return "Разреши «Голосу» доступ к микрофону в настройках macOS."
        }
        await app.warmupModelIfAvailable()
        guard owner == nil, app.available(), !app.monitoring, coordinator.state == .idle else {
            return "Микрофон занят. Заверши запись и попробуй ещё раз."
        }
        guard models.installed else { return Self.missingModelMessage }
        return app.provider.usable ? nil : Self.modelLoadFailedMessage
    }

    public func startDraft(id: UUID, receive: @escaping (String)->Void, level: @escaping (Float)->Void, done: @escaping (String)->Void) {
        guard !isolated else { return done("В тестовой копии микрофон отключён.") }
        guard !legacyRunning else { return done("Закрой отдельную копию «Голоса», чтобы начать диктовку.") }
        guard let c = enable() else { return done("Диктовка недоступна. Проверь, нет ли активной записи.") }
        guard c.modelManager.isInstalled(.gigaam) else {
            return done(Self.missingModelMessage)
        }
        guard owner == nil, !c.monitoring, c.dictation.reserveDraft(receive) else {
            return done("Уже идёт диктовка или калибровка.")
        }
        c.hideShortcutHint()
        owner = id
        completion = done
        if Permissions.microphoneStatus() == .notDetermined {
            Permissions.requestMicrophone { [weak self] _ in
                guard let self, self.owner == id else { return }
                self.beginDraft(c, id: id, level: level)
            }
            return
        }
        beginDraft(c, id: id, level: level)
    }
    private func beginDraft(_ c: AppCoordinator, id: UUID, level: @escaping (Float)->Void) {
        guard Permissions.microphoneStatus() == .authorized else {
            return complete("Разреши «Голосу» доступ к микрофону в настройках macOS.")
        }
        guard c.available(), !c.monitoring, c.dictation.state == .idle,
                  c.dictation.draftDestination != nil, c.dictation.transcriptCapture == nil else { return complete("Микрофон занят.") }
        waveform = c.audio.$level.dropFirst().sink(receiveValue: level)
        Task {
            await c.warmupModelIfAvailable()
            guard owner == id else { return }
            guard c.modelManager.installed else { return complete(Self.missingModelMessage) }
            guard c.provider.usable else { return complete(Self.modelLoadFailedMessage) }
            guard c.available(), !c.monitoring, c.dictation.state == .idle,
                  c.dictation.draftDestination != nil, c.dictation.transcriptCapture == nil else { return complete("Микрофон занят.") }
            c.dictation.handle(.toggleTriggered)
        }
    }
    public func stopDraft(id: UUID, cancel: Bool) {
        guard id == owner, let c = coordinator else { return }
        if cancel || c.dictation.state == .idle {
            complete("")
            c.dictation.cancelToIdle()
        } else if c.dictation.state != .transcribing { c.dictation.handle(.toggleTriggered) }
    }
}
