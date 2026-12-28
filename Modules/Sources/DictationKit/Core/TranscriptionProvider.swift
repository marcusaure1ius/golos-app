import Foundation

/// Источник транскрипции. В MVP единственная реализация — локальный sidecar.
/// Архитектурно protocol позволяет позже добавить cloud-провайдеры.
@MainActor protocol TranscriptionProvider: AnyObject {
    /// Запустить провайдера (например, sidecar) и загрузить указанную модель.
    func start(modelDir: URL) async throws

    /// Сбросить счётчик samples нового сессии. Синхронный — вызывать ДО beginSession,
    /// иначе tap-данные с микрофона могут уйти в счётчик раньше reset'а.
    func resetSampleCounter()

    /// Начать новую сессию записи — после этого вызовы `feed` будут учтены.
    /// `biasTerms` — слова для contextual biasing (правильные написания из словаря).
    func beginSession(biasTerms: [String]) async throws

    /// Прокачать сэмплы 16kHz mono Int16 PCM (little-endian).
    /// Семантика — non-blocking: данные кладутся в выходной буфер.
    func feed(samples: Data) throws

    /// Дождаться что все ранее feed'нутые семплы попали в transport.
    func flushSamples() async throws

    /// Закончить запись и дождаться финального transcript.
    func finalize() async throws -> Transcript

    /// Отменить текущую сессию (если есть).
    func cancel() async

    /// Завершить провайдера (graceful).
    func shutdown() async

    /// Stream партиалов; в MVP может не выдавать ничего.
    var partials: AsyncStream<String> { get }
}

struct Transcript: Equatable {
    let text: String
    let durationMs: UInt64
}

enum TranscriptionError: Error, Equatable, LocalizedError {
    case sidecarNotRunning
    case modelLoadFailed(String)
    case transcribeFailed(String)
    case timeout
    case protocolError(String)
    case audioUnavailable
    case microphoneUnavailable
    case selectedMicrophoneUnavailable

    var errorDescription: String? {
        switch self {
        case .sidecarNotRunning: "Распознавание остановилось. Начни диктовку ещё раз."
        case .modelLoadFailed: "Не удалось загрузить GigaAM. Проверь модель в настройках."
        case .timeout: "Распознавание не ответило вовремя. Попробуй ещё раз."
        case .audioUnavailable: "Связь с распознавателем прервалась. Повтори диктовку."
        case .selectedMicrophoneUnavailable: "Выбери доступный микрофон в настройках «Голоса»."
        case .microphoneUnavailable: "Микрофон недоступен. Проверь устройство и доступ к микрофону."
        case .protocolError, .transcribeFailed: "Не удалось распознать речь. Попробуй ещё раз."
        }
    }
}
