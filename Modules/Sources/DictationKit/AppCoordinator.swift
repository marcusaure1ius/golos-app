import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Корневой объект, который держит все singleton-сервисы и связывает их.
@MainActor
final class AppCoordinator: ObservableObject {
    let provider: LocalGigaAMProvider
    let injector: ClipboardPasteInjector
    let dictation: DictationCoordinator
    let audio = AudioCapture()
    let pill = PillWindow()
    let modelManager: SpeechModelInstaller
    var hotkeys: HotkeyManager?
    var available = { true }
    var monitoring = false

    @Published private(set) var permissionIssue: String?

    private var captureObserver: AnyCancellable?
    private var activationObserver: AnyCancellable?
    private var shortcutHint: Task<Void, Never>?
    private(set) var didStart = false
    private(set) var globalShortcutEnabled = false
    private var hotkeysRunning = false

    init(modelManager: SpeechModelInstaller) {
        self.modelManager = modelManager
        let prov = LocalGigaAMProvider()
        self.provider = prov
        let inj = ClipboardPasteInjector()
        self.injector = inj
        self.dictation = DictationCoordinator(provider: prov, injector: inj)
    }

    /// Запускает все системные компоненты. Идемпотентно — вызывать один раз.
    func start(globalShortcut: Bool) {
        guard !didStart else { return }
        didStart = true

        // Бэкфилл статистики из истории — один раз, ДО первой диктовки. Если запустить
        // позже (напр. при открытии пейна), record() уже наполнит buckets и seedIfNeeded
        // пропустит историю — тоталы за всё время потеряются.
        Task { await StatsStore.shared.seedIfNeeded(from: HistoryStore.shared.all()) }

        provider.onDisconnect = { [weak self] in
            self?.dictation.disconnected()
        }
        // Apply audio settings
        audio.applySettings(
            deviceUid: AppSettings.shared.deviceUid,
            voiceProcessingEnabled: AppSettings.shared.noiseReduction
        )

        // Register the event tap only after explicit activation and permission.
        self.hotkeys = HotkeyManager(
            holdThresholdMs: AppSettings.shared.holdMs,
            doubleTapWindowMs: AppSettings.shared.doubleTapMs,
            boundKeycode: Int64(AppSettings.shared.hotkeyKeycode)
        ) { [weak self] e in
            guard let self, self.globalShortcutEnabled, !self.monitoring,
                  self.dictation.draftDestination == nil, self.dictation.transcriptCapture == nil else { return }
            if self.dictation.state == .idle {
                guard self.available(), e == .toggleTriggered || e == .pttPressed else { return }
                guard self.modelManager.installed else {
                    self.showShortcutHint(.error(message: DictationFeature.missingModelMessage))
                    return
                }
                guard Permissions.microphoneStatus() == .authorized else {
                    self.showShortcutHint(.error(message: "Разреши доступ к микрофону в разделе «Диктовка»."))
                    return
                }
                if !self.provider.usable {
                    self.showShortcutHint(.preparing)
                    Task { [weak self] in
                        guard let self else { return }
                        await self.warmupModelIfAvailable()
                        if !self.provider.usable && self.shortcutHint != nil {
                            self.showShortcutHint(.error(message: DictationFeature.modelLoadFailedMessage))
                        }
                    }
                    return
                }
            }
            self.dictation.handle(e)
        }
        setGlobalShortcut(globalShortcut)
        activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.startHotkeysIfNeeded() }

        let dictation = self.dictation
        dictation.stopAndDrain = { [weak self] session in self?.audio.finish(session: session) }
        audio.onSamples = { [weak dictation] session, samples in
            dictation?.receiveInput(samples, session: session)
        }
        audio.onFailure = { [weak dictation] session in
            dictation?.receiveInput(nil, session: session)
        }

        // Audio level → pill
        Task { @MainActor [weak self] in
            guard let self else { return }
            for await level in self.audio.$level.values {
                self.pill.viewModel.appendLevel(level)
            }
        }

        captureObserver = Self.observeCapture(dictation, available: { [weak self] in self?.available() == true },
            start: { [weak self] in
                guard let self else { throw TranscriptionError.audioUnavailable }
                do {
                    try self.audio.start(session: self.dictation.session)
                    self.permissionIssue = nil
                }
                catch {
                    self.permissionIssue = ((error as? TranscriptionError) ?? .microphoneUnavailable).localizedDescription
                    throw error
                }
            }, stop: { [weak self] in self?.audio.stop() },
            hintVisible: { [weak self] in self?.shortcutHint != nil },
            present: { [weak self] phase in
                guard let self else { return }
                self.hideShortcutHint()
                guard let phase else { self.pill.hide(); return }
                self.pill.viewModel.shortcut = DictationModifier(rawValue: AppSettings.shared.hotkeyKeycode) ?? .rightOption
                if case .recording = phase { self.pill.viewModel.resetHistory() }
                self.pill.viewModel.state = phase
                self.pill.show()
            })

    }

    func hideShortcutHint() {
        guard let shortcutHint else { return }
        shortcutHint.cancel()
        self.shortcutHint = nil
        pill.hide()
    }

    private func showShortcutHint(_ phase: PillState) {
        guard globalShortcutEnabled, available(), dictation.state == .idle,
              dictation.draftDestination == nil, dictation.transcriptCapture == nil else { return }
        hideShortcutHint()
        pill.viewModel.state = phase
        pill.show()
        shortcutHint = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.hideShortcutHint()
        }
    }

    func setGlobalShortcut(_ enabled: Bool) {
        guard globalShortcutEnabled != enabled else { return }
        globalShortcutEnabled = enabled
        if enabled {
            startHotkeysIfNeeded()
            Task { @MainActor [weak self] in await self?.warmupModelIfAvailable() }
        } else {
            hideShortcutHint()
            hotkeys?.stop()
            hotkeysRunning = false
            if dictation.draftDestination == nil, dictation.transcriptCapture == nil, dictation.state != .idle {
                dictation.cancelToIdle()
            }
        }
    }

    func startHotkeysIfNeeded() {
        guard globalShortcutEnabled, !hotkeysRunning, let hm = hotkeys else { return }
        guard Permissions.inputMonitoringGranted() else {
            Log.coordinator.info("hotkeys: awaiting Input Monitoring")
            return
        }
        do {
            try hm.start()
            hotkeysRunning = true
            permissionIssue = nil
            Log.coordinator.info("hotkeys started")
        } catch {
            Log.coordinator.error("hotkeys start failed: \(error.localizedDescription, privacy: .public)")
            permissionIssue = "Не удалось включить клавишу. Проверь мониторинг ввода в настройках macOS."
        }
    }

    /// Грузит модель в sidecar и прогревает аудио, если модель уже скачана.
    /// Идемпотентно (warmup сам по себе идемпотентен). Зовётся при старте и
    /// после скачивания модели в онбординге.
    private var loading: Task<Void,Never>?
    func warmupModelIfAvailable() async {
        if let loading { await loading.value; return }
        let task = Task { await self.loadInstalledModel() }
        loading = task
        await task.value
        loading = nil
    }
    private func loadInstalledModel() async {
        guard let dir = await modelManager.installation?.verifiedDirectory() else {
            Log.coordinator.info("no verified local model available")
            return
        }
        do {
            try await dictation.warmup(modelDir: dir)
            Log.coordinator.info("warmup succeeded for \(ModelDescriptor.gigaam.id, privacy: .public)")
            // Прогрев Voice Processing AU — иначе первый start() блокирует MainActor 2-3s.
            if available(), Permissions.microphoneStatus() == .authorized { audio.prewarm() }
        } catch {
            Log.coordinator.error("warmup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Queue state delivery until @Published has set its value. A microphone
    /// error can synchronously publish the next state inside this handler.
    static func observeCapture(_ dictation: DictationCoordinator, available: @escaping () -> Bool,
                               start: @escaping () throws -> Void, stop: @escaping () -> Void,
                               hintVisible: @escaping () -> Bool = { false },
                               present: @escaping (PillState?) -> Void) -> AnyCancellable {
        var shown: PillState?
        func show(_ phase: PillState?) {
            guard shown != phase || hintVisible() else { return }
            shown = phase
            present(phase)
        }
        return dictation.$state.receive(on: DispatchQueue.main).sink { [weak dictation] state in
            guard let dictation, dictation.state == state else { return }
            guard state == .idle || available() else {
                stop()
                dictation.cancelToIdle()
                show(nil)
                return
            }
            let external = dictation.showsExternalPill
            switch state {
            case .idle:
                stop()
                show(nil)
            case .preparing(let mode), .recording(let mode, _):
                do {
                    try start()
                    show(external ? .recording(mode: mode) : nil)
                } catch {
                    stop()
                    Log.coordinator.error("audio start failed: \(error.localizedDescription, privacy: .private)")
                    let issue = (error as? TranscriptionError) ?? .microphoneUnavailable
                    show(external ? .error(message: issue.localizedDescription) : nil)
                    dictation.failCapture(issue)
                }
            case .transcribing:
                stop()
                show(external ? .transcribing : nil)
            case .error(let message):
                stop()
                show(external ? .error(message: message) : nil)
            }
        }
    }
}
