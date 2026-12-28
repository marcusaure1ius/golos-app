import Foundation
import Combine

/// Управляет проходом калибровки: показывает фразы, записывает их через координатор
/// (в режиме «перехвата», без вставки), собирает пары «эталон ↔ распознанное»,
/// считает результат и применяет его в словарь.
@MainActor
final class CalibrationSession: ObservableObject {

    enum Phase: Equatable {
        case intro
        case recording
        case results
    }

    @Published private(set) var phase: Phase = .intro
    @Published private(set) var index: Int = 0
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var waiting = false
    @Published private(set) var failure: String?
    private var observation: AnyCancellable?

    @Published private(set) var result: CalibrationResult?

    let phrases: [String]
    private var pairs: [CalibrationPair] = []
    private weak var coordinator: DictationCoordinator?

    init(phrases: [String] = Array(CalibrationPhrases.all.prefix(12))) {
        self.phrases = phrases
    }

    var currentPhrase: String { phrases.indices.contains(index) ? phrases[index] : "" }
    var progress: (done: Int, total: Int) { (index, phrases.count) }
    /// Достаточно ли собрано, чтобы завершить досрочно.
    var canFinishEarly: Bool { pairs.count >= 3 && !isRecording && !waiting }

    // MARK: - Жизненный цикл

    func begin(coordinator: DictationCoordinator) {
        guard phase == .intro, coordinator.state == .idle, coordinator.draftDestination == nil,
              coordinator.transcriptCapture == nil, !phrases.isEmpty else {
            failure = "Заверши текущую диктовку перед калибровкой."
            return
        }
        self.coordinator = coordinator
        failure = nil
        observation = coordinator.$state.sink { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .idle:
                self.isRecording = false
                self.waiting = false
            case .preparing, .recording:
                self.failure = nil
                self.isRecording = true
                self.waiting = false
            case .transcribing:
                self.isRecording = false
                self.waiting = true
            case .error(let reason):
                self.failure = reason
                self.isRecording = false
                self.waiting = true
            }
        }
        pairs.removeAll()
        index = 0
        result = nil
        isRecording = false
        // Перехватываем распознанный текст вместо вставки.
        coordinator.transcriptCapture = { [weak self] text in
            self?.captured(text)
        }
        phase = .recording
    }

    /// Старт/стоп записи текущей фразы (программный toggle координатора).
    func toggleRecord() {
        guard phase == .recording, !waiting, let coordinator else { return }
        coordinator.handle(.toggleTriggered)
    }

    /// Прервать калибровку без применения.
    func cancel() {
        observation = nil
        if let coordinator {
            if coordinator.state != .idle { coordinator.cancelToIdle() }
            coordinator.transcriptCapture = nil
        }
        coordinator = nil
        isRecording = false
        waiting = false
        failure = nil
        phase = .intro
    }

    /// Досрочно завершить и посчитать результат по собранному.
    func finishEarly() {
        guard phase == .recording, canFinishEarly, coordinator?.state == .idle else { return }
        finalizeResult()
    }

    // MARK: - Приём распознанного

    private func captured(_ text: String) {
        guard phase == .recording else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failure = "Не удалось расслышать фразу. Повтори запись."
            return
        }
        isRecording = false
        pairs.append(CalibrationPair(expected: currentPhrase, heard: text))
        if index + 1 < phrases.count {
            index += 1
        } else {
            finalizeResult()
        }
    }

    private func finalizeResult() {
        observation = nil
        coordinator?.transcriptCapture = nil
        coordinator = nil
        waiting = false
        result = CalibrationAnalyzer.analyze(pairs)
        phase = .results
    }

    // MARK: - Применение

    /// Записать найденные правила замены в словарь (они же работают как bias).
    func apply() async {
        guard let result else { return }
        for s in result.suggestions {
            await DictionaryStore.shared.add(pattern: s.pattern, replacement: s.replacement)
        }
    }
}
