import Foundation
import DictationKit

/// Пользовательский выбор ASR-модели: скорость (GigaAM) или качество (Whisper).
enum ASRModelChoice: String, CaseIterable, Codable {
    case speed     // GigaAM-v3 CTC
    case quality   // Whisper large-v3

    var displayName: String {
        switch self {
        case .speed:   return "GigaAM v3"
        case .quality: return "Whisper large-v3"
        }
    }

    var engine: ASREngine { self == .speed ? .gigaam : .whisper }

    /// Идентификатор модели для meta.asrModel и шапки транскрипта.
    var modelId: String {
        switch self {
        case .speed:   return "gigaam-v3"
        case .quality: return "whisper-large-v3"
        }
    }

    /// Путь к модели для sidecar: GigaAM — каталог; Whisper — файл .bin.
    var modelPath: URL {
        switch self {
        case .speed:   return SpeechModels.gigaAM.directory
        case .quality: return SpeechModels.whisper
        }
    }
}

/// Выбор распознавания встреч. Диктовка всегда использует GigaAM.
enum ASRSettings {
    private static let key = "asrModelChoice"
    static var current: ASRModelChoice {
        get { (AppPreferences.current.string(forKey: key)).flatMap(ASRModelChoice.init) ?? .speed }
        set { AppPreferences.current.set(newValue.rawValue, forKey: key) }
    }
}
