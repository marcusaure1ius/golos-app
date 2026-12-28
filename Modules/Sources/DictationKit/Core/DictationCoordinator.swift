import Foundation

/// Результат одного цикла диктовки: распознанный текст и исход вставки.
struct DictationOutcome: Equatable {
    let text: String
    let outcome: InjectionOutcome
}

@MainActor
final class DictationCoordinator: ObservableObject {
    enum State: Equatable {
        case idle
        case preparing(mode: Mode)
        case recording(mode: Mode, startedAt: Date)
        case transcribing
        case error(message: String)
    }
    enum Mode: Equatable { case ptt, toggle }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastError: String? = nil
    @Published private(set) var lastOutcome: DictationOutcome? = nil

    /// Когда задан — распознанный текст уходит сюда (сырой, без чистки/словаря/вставки),
    /// а обычная вставка/история/статистика пропускаются. Используется калибровкой,
    /// чтобы измерять именно вывод модели. Биасинг при этом тоже отключается.
    var transcriptCapture: ((String) -> Void)?

    var draftDestination: ((String) -> Void)?

    /// Hold the destination across macOS permission prompts and model warmup.
    func reserveDraft(_ destination: @escaping (String) -> Void) -> Bool {
        guard state == .idle, transcriptCapture == nil, draftDestination == nil else { return false }
        draftDestination = destination
        return true
    }

    // Freeze the recipient when recording starts. Removing a sheet or a
    // composer while the recogniser is running must never switch to paste.
    private enum Recipient {
        case external
        case draft((String) -> Void)
        case calibration((String) -> Void)
    }
    /// Keep the UI destination stable throughout finalization and failure.
    /// Inline controls own drafts and calibration. Only other apps need a HUD.
    private(set) var showsExternalPill = true
    private var recipient: Recipient?
    private var preRoll = Data()
    private(set) var session = UUID()
    var stopAndDrain: ((UUID) -> Data?)?
    private var cancellation: Task<Void,Never>?
    private var operation: Task<Void,Never>?
    func disconnected() {
        warmedModelDir = nil
        switch state {
        case .idle, .error: break
        default: failCapture(.audioUnavailable)
        }
    }
    private let provider: TranscriptionProvider
    private let injector: TextInjector
    private let minSessionMs: Int
    private var warmedModelDir: URL?

    init(provider: TranscriptionProvider, injector: TextInjector, minSessionMs: Int = 200) {
        self.provider = provider
        self.injector = injector
        self.minSessionMs = minSessionMs
    }

    /// Поднять provider и загрузить модель. Идемпотентно: повторный вызов с тем же
    /// каталогом — no-op (модель не грузится в sidecar дважды).
    func warmup(modelDir: URL) async throws {
        if warmedModelDir == modelDir && (provider as? LocalGigaAMProvider)?.usable != false { return }
        try await provider.start(modelDir: modelDir)
        warmedModelDir = modelDir
    }

    func cancelToIdle() {
        resetSession()
        state = .idle
    }

    private func resetSession() {
        recipient = nil
        preRoll.removeAll()
        session = UUID()
        let prior = operation
        operation = nil
        let lastCancel = cancellation
        cancellation = Task { [provider] in
            await lastCancel?.value
            await prior?.value
            await provider.cancel()
        }
    }

    /// Returning to idle signals success to the draft owner. Report a failure
    /// first and discard the entire capture rather than inserting partial text.
    func failCapture(_ failure: TranscriptionError) {
        resetSession()
        let token = session
        lastError = failure.localizedDescription
        state = .error(message: failure.localizedDescription)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, token == self.session, case .error = self.state else { return }
            self.state = .idle
        }
    }

    func receiveInput(_ frame: Data?, session: UUID) {
        guard self.session == session else { return }
        switch state {
        case .preparing, .recording:
            guard let frame else { return failCapture(.microphoneUnavailable) }
            feed(samples: frame)
        default: break
        }
    }

    /// Шлёт PCM-сэмплы в провайдер во время recording или preparing.
    func feed(samples: Data) {
        switch state {
        case .preparing:
            // Keep the beginning of this utterance out of the previous session's FIFO.
            guard preRoll.count + samples.count <= 16_000 * 2 * 40 else { return failCapture(.audioUnavailable) }
            preRoll.append(samples)
            return
        case .recording: break
        default: return
        }
        do { try provider.feed(samples: samples) }
        catch { failCapture(.audioUnavailable) }
    }

    /// Главный entry для входящих событий.
    func handle(_ event: HotkeyEvent) {
        switch (state, event) {
        case (.preparing(.ptt), .pttCancelled), (.recording(.ptt, _), .pttCancelled):
            cancelToIdle()
        case (.idle, .pttPressed):
            startRecording(mode: .ptt)
        case (.recording(.ptt, _), .pttReleased):
            finishRecording()
        case (.idle, .toggleTriggered):
            startRecording(mode: .toggle)
        case (.recording(.toggle, _), .toggleTriggered):
            finishRecording()
        case (.preparing(.ptt), .pttReleased):
            // beginSession ещё в полёте — отменяем session preparation.
            cancelToIdle()
        case (.preparing(.toggle), .toggleTriggered):
            cancelToIdle()
        default:
            Log.coordinator.warning("ignoring \(String(describing: event), privacy: .public) in \(String(describing: self.state), privacy: .public)")
        }
    }

    private func startRecording(mode: Mode) {
        session = UUID()
        let token = session
        let started = Date()
        let training = transcriptCapture != nil
        showsExternalPill = !training && draftDestination == nil
        if let capture = transcriptCapture {
            recipient = .calibration(capture)
        } else if let destination = draftDestination {
            recipient = .draft(destination)
        } else {
            recipient = .external
            (injector as? ClipboardPasteInjector)?.captureRecipient()
        }
        preRoll.removeAll()
        state = .preparing(mode: mode)
        let pending = cancellation
        operation = Task {
            do {
                await pending?.value
                guard token == session else { return }
                // Термины для biasing — правильные написания из включённых правил словаря.
                // В режиме калибровки биасинг отключаем, чтобы измерить сырой вывод модели.
                let biasTerms: [String] = training ? [] : await DictionaryStore.shared.all()
                    .filter { $0.enabled && !$0.replacement.isEmpty }
                    .map { $0.replacement }
                guard token == session else { return }
                provider.resetSampleCounter()
                try await provider.beginSession(biasTerms: biasTerms)
                // Защита от race: пока beginSession был в полёте, user мог отпустить
                // хоткей и state ушёл в .idle/.transcribing/.error — нельзя
                // перезаписывать поверх.
                guard token == session else { return }
                if case .preparing(let m) = self.state {
                    if !preRoll.isEmpty {
                        try provider.feed(samples: preRoll)
                        preRoll.removeAll()
                    }
                    self.state = .recording(mode: m, startedAt: started)
                    Sounds.recordStart()
                }
            } catch {
                guard token == session else { return }
                if case .preparing = self.state {
                    failCapture((error as? TranscriptionError) ?? .audioUnavailable)
                }
            }
        }
    }

    private func finishRecording() {
        guard case .recording(_, let started) = state else { return }
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        if duration < minSessionMs {
            cancelToIdle()
            return
        }
        // Close the tap before transitioning to transcription, while this
        // utterance still accepts its final frames and any conversion error.
        if let stopAndDrain {
            let ticket = session
            guard let tail = stopAndDrain(ticket) else { return failCapture(.microphoneUnavailable) }
            if !tail.isEmpty { receiveInput(tail, session: ticket) }
            guard ticket == session, case .recording = state else { return }
        }
        Sounds.recordStop()
        let token = session
        guard let target = recipient else { return cancelToIdle() }
        recipient = nil
        state = .transcribing
        operation = Task {
            do {
                Log.coordinator.info("finalizing — flushing samples")
                guard token == session else { return }
                try await provider.flushSamples()
                guard token == session else { return }
                Log.coordinator.info("finalizing — calling sidecar")
                let result = try await provider.finalize()
                guard token == session else { return }
                // Режим калибровки: отдаём сырой текст наружу, без вставки/истории/словаря.
                if case .calibration(let capture) = target {
                    Log.coordinator.info("calibration capture: '\(result.text, privacy: .private)'")
                    capture(result.text)
                    self.state = .idle
                    return
                }
                // Постобработка до истории/статистики/вставки: сначала чистим хезитации
                // («э-э», «мм»…), затем применяем пользовательский словарь замен.
                let cleaned = FillerCleaner.clean(result.text)
                let text = TranscriptCorrector.apply(cleaned, rules: await DictionaryStore.shared.all())
                guard token == session else { return }
                Log.coordinator.info("got transcript: '\(text, privacy: .private)' (\(result.durationMs, privacy: .public)ms)")
                if !text.isEmpty {
                    let now = Date()
                    Task { await HistoryStore.shared.add(text: text, date: now) }
                    Task { await StatsStore.shared.record(wordCount: StatsAggregator.wordCount(text), date: now) }
                }
                if case .draft(let destination) = target {
                    destination(text)
                    self.state = .idle
                    return
                }
                let outcome = await injector.inject(text: text)
                Log.coordinator.info("inject outcome: \(String(describing: outcome), privacy: .public)")
                guard token == session else { return }
                self.lastOutcome = DictationOutcome(text: text, outcome: outcome)
                if case .copiedToClipboard = outcome {
                    Notifications.show(title: L10n.notifClipboard, body: L10n.notifClipboardBody)
                }
                self.state = .idle
            } catch {
                guard token == session else { return }
                Log.coordinator.error("finalize/inject failed: \(error.localizedDescription, privacy: .public)")
                failCapture((error as? TranscriptionError) ?? .audioUnavailable)
            }
        }
    }
}
