import Combine
import SwiftUI
import WorkspaceKit

/// Настройки UI. Тема — отдельный ключ; модель ASR делит ключ `asrModelChoice`
/// с `ASRSettings.current`, поэтому выбор в настройках и в пайплайне согласован.
@MainActor
final class UISettings: ObservableObject {
    static let shared = UISettings(defaults: AppPreferences.current)

    enum ThemeMode: String, CaseIterable, Identifiable {
        case auto, light, dark
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto:  return "Авто"
            case .light: return "Светлая"
            case .dark:  return "Тёмная"
            }
        }
    }

    @Published var themeMode: ThemeMode {
        didSet { defaults.set(themeMode.rawValue, forKey: "ui.themeMode") }
    }
    @Published var modelChoice: ASRModelChoice {
        didSet { defaults.set(modelChoice.rawValue, forKey: "asrModelChoice") }
    }
    // Consent for selected project fragments does not authorize automatically
    // sending entire meeting transcripts. A separate, explicit opt-in is needed.
    @Published var automaticSummaries: Bool {
        didSet { defaults.set(automaticSummaries, forKey: "llm.automaticSummaries") }
    }
    @Published var llmEnabled: Bool {
        didSet { defaults.set(llmEnabled, forKey: "llm.enabled") }
    }
    /// Порог архивации записей в днях: готовые встречи старше срока сжимаются (#83).
    @Published var archiveDays: Int {
        didSet { defaults.set(archiveDays, forKey: "archive.days") }
    }
    /// Авто-архивация включена: готовые встречи старше порога сжимаются в CAF-FLAC
    /// при запуске и раз в 6 часов (#129). По умолчанию включена — поведение прежнего
    /// preview, где авто-прогоны шли без выключателя; ручная кнопка работает всегда.
    @Published var archiveEnabled: Bool {
        didSet { defaults.set(archiveEnabled, forKey: "archive.enabled") }
    }

    enum GenerationModel: String, CaseIterable {
        case deepSeek = "deepseek/deepseek-v4.1-flash"
        case qwen = "qwen/qwen3.6-flash"

        var title: String {
            switch self {
            case .deepSeek: "DeepSeek V4.1 Flash"
            case .qwen: "Qwen 3.6 Flash"
            }
        }
    }

    /// Конспекты и фоновое пополнение памяти сохраняют отдельные разрешения OpenRouter.
    @Published var generationModel: GenerationModel {
        didSet {
            // Preserve 1.0.x's chat model on the first edit of the independent
            // background preference, even if a custom server is active.
            if oldValue != generationModel && connections.models[ModelEndpoint.openRouter.id] == nil {
                connections.keepLegacyChatModel(oldValue.rawValue)
            }
            defaults.set(generationModel.rawValue, forKey: "llm.generationModel")
        }
    }
    // The model directory is a convenience within one session, never a
    // persisted record of every model exposed by a private server.
    var modelCatalog: [ModelEndpoint: [String]] = [:]

    @Published var connections: ChatConnections {
        didSet {
            if let data = try? JSONEncoder().encode(connections) { defaults.set(data, forKey: "llm.chatConnections") }
        }
    }
    var chatRoute: ModelRoute { connections.route(fallback: generationModel.rawValue) }

    /// API-ключ OpenRouter — хранится в Keychain, не в UserDefaults.
    var openRouterKey: String {
        get { Keychain.get(account: Keychain.openRouterAccount) ?? "" }
        set { Keychain.set(newValue, account: Keychain.openRouterAccount) }
    }

    private let defaults: UserDefaults

    /// В приложении — только `shared` с валидированным профилем backend;
    /// прямой init — для тестов и изолированных проверок.
    init(defaults: UserDefaults) {
        self.defaults = defaults
        let d = defaults
        themeMode = d.string(forKey: "ui.themeMode").flatMap(ThemeMode.init) ?? .auto
        modelChoice = d.string(forKey: "asrModelChoice").flatMap(ASRModelChoice.init) ?? .speed
        llmEnabled = d.bool(forKey: "llm.enabled")
        automaticSummaries = d.bool(forKey: "llm.automaticSummaries")
        archiveDays = Self.loadArchiveDays(from: d)
        archiveEnabled = (d.object(forKey: "archive.enabled") as? Bool) ?? true
        generationModel = Self.loadGenerationModel(from: d)
        connections = ChatConnections.load(d.data(forKey: "llm.chatConnections"))
    }

    /// Порог архивации: сохранённое значение или дефолт 90 дней; мусорное — дефолт.
    private static func loadArchiveDays(from d: UserDefaults) -> Int {
        guard let days = d.object(forKey: "archive.days") as? Int, days > 0 else { return 90 }
        return days
    }

    /// Миграция двух прежних ключей: новый ключ → «модель конспектов»
    /// (последний явный выбор пользователя) → прежняя общая модель → дефолт.
    private static func loadGenerationModel(from d: UserDefaults) -> GenerationModel {
        if let raw = d.string(forKey: "llm.generationModel"), let model = GenerationModel(rawValue: raw) { return model }
        if let raw = d.string(forKey: "llm.meetingModel"), let model = GenerationModel(rawValue: raw) { return model }
        if let raw = d.string(forKey: "llm.model"), let model = GenerationModel(rawValue: raw) { return model }
        return .deepSeek
    }
}
