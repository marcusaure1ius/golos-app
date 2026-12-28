import SwiftUI
import WorkspaceKit
import DictationKit
import UniformTypeIdentifiers

/// Shared recording and data controls for the workspace and the standalone test host.
struct SettingsScreen: View {
    var embedded = false
    @Environment(\.palette) var p
    @ObservedObject private var settings = UISettings.shared
    @State private var archivingNow = false
    @State private var archiveRunResult: String?

    /// Ручной проход архивации (#129): работает и при выключенной авто-архивации,
    /// явное действие пользователя. Список встреч подтянет статусы на `.onAppear`.
    private func runArchiveNow() {
        guard let runner = ProductionArchive.shared, !archivingNow else { return }
        archivingNow = true
        archiveRunResult = nil
        Task {
            let count = await runner.runOnce(force: true)
            archiveRunResult = count > 0
                ? "Сжато встреч: \(count). Аудио теперь в lossless FLAC."
                : "Готово: встречи старше срока уже сжаты."
            archivingNow = false
        }
    }

    var page: PreferencePage?
    @State private var showingPolicies = false
    @ObservedObject private var projects = ProjectLibrary.shared

    var body: some View {
        if let page {
            section(page)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    GSectionHeader("Настройки")
                    GCard {
                        GSettingRow("Тема", showTopDivider: false) {
                            Picker("Тема", selection: $settings.themeMode) {
                                ForEach(UISettings.ThemeMode.allCases) { Text($0.title).tag($0) }
                            }.labelsHidden()
                        }
                    }
                    ForEach([PreferencePage.models, .connections, .recording, .storage, .privacy], id: \.self) {
                        section($0)
                    }
                }.padding(.horizontal, 56).padding(.vertical, 38)
            }
        }
    }

    @ViewBuilder private func choice<T: Hashable>(_ title: String, _ selection: Binding<T>,
                                                   _ values: [T], label: @escaping (T) -> String) -> some View {
        if embedded {
            WorkspaceChoice(title, selection: selection, choices: values, label: label)
        } else {
            Picker(title, selection: selection) {
                ForEach(values, id: \.self) { Text(label($0)).tag($0) }
            }.labelsHidden().fixedSize()
        }
    }

    @ObservedObject private var speech = DictationFeature.shared.models
    @State private var whisperError: String?

    private var speechModels: some View {
        let available = SpeechModels.available
        let whisperInstalled = available.contains(.quality)
        let selected = SpeechModels.active(settings.modelChoice, in: available)
        return VStack(alignment: .leading, spacing: 10) {
            GSectionHeader("Распознавание речи", desc: "Записи и диктовка распознаются на этом Mac.")
            GCard {
                GSettingRow("GigaAM v3", desc: "Одна модель для диктовки и встреч.", showTopDivider: false) {
                    if let fraction = speech.fraction {
                        HStack(spacing: 8) {
                            ProgressView(value: fraction).frame(width: 74)
                            Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        }.accessibilityElement(children: .combine).accessibilityLabel("Загрузка GigaAM")
                        Button("Отменить") { speech.cancel() }.buttonStyle(GhostButton())
                            .accessibilityLabel("Отменить загрузку GigaAM")
                    } else if speech.checking {
                        Text("Проверяем файлы…").foregroundStyle(p.muted)
                    } else if available.contains(.speed) {
                        Label("Установлена", systemImage: "checkmark").foregroundStyle(p.muted)
                    } else {
                        Button(speech.repairNeeded ? "Восстановить GigaAM" : "Скачать · 886 МБ") { Task { await speech.install() } }
                            .buttonStyle(GhostButton()).disabled(!UnifiedRuntime.enabled || AppRuntime.isTestHost)
                    }
                }
                GSettingRow("Whisper large-v3", desc: whisperInstalled
                            ? "Подключена для расшифровки встреч."
                            : "Дополнительно для встреч. Подойдёт файл ggml-large-v3.bin (3,1 ГБ).") {
                    Button(whisperInstalled ? "Сменить файл…" : "Выбрать файл…") { chooseWhisper() }
                        .buttonStyle(GhostButton()).disabled(!UnifiedRuntime.enabled || AppRuntime.isTestHost)
                }
                GSettingRow("Расшифровка встреч", desc: recogniserCaption(selected)) {
                    if available.count > 1 {
                        choice("Расшифровка встреч", $settings.modelChoice, available) { $0.displayName }
                    } else {
                        Text(selected?.displayName ?? "Нет модели").foregroundStyle(p.muted)
                    }
                }
            }
            if speech.repairNeeded, !speech.checking, speech.fraction == nil, speech.failure == nil {
                Text("Файлы GigaAM повреждены или не полностью загружены. Для восстановления потребуется до 886 МБ.")
                    .font(.system(size: 13)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let error = speech.failure, !available.contains(.speed) {
                Text(error).font(.system(size: 13)).foregroundStyle(p.danger).fixedSize(horizontal: false, vertical: true)
            }
            if let whisperError {
                Text(whisperError).font(.system(size: 13)).foregroundStyle(p.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await speech.checkInstallation() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await speech.checkInstallation() }
        }
    }

    private func recogniserCaption(_ selected: ASRModelChoice?) -> String {
        guard let selected else {
            return AppRuntime.isTestHost ? "В тестовой копии установка моделей отключена."
                : "Скачай GigaAM или подключи Whisper. Записи можно расшифровать позже."
        }
        if selected != settings.modelChoice {
            return "\(settings.modelChoice.displayName) недоступна. Сейчас используется \(selected.displayName)."
        }
        return "Для новых записей и повторной расшифровки."
    }

    private func chooseWhisper() {
        let panel = NSOpenPanel()
        panel.title = "Подключить Whisper large-v3"
        panel.prompt = "Подключить"
        panel.message = "Выбери модель ggml-large-v3.bin. Файл останется на своём месте."
        if let binary = UTType(filenameExtension: "bin") { panel.allowedContentTypes = [binary] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard SpeechModels.selectWhisper(url, in: AppPreferences.current) else {
            whisperError = "Проверь файл. Нужна полная модель Whisper large-v3 в формате GGML (FP16, 3,1 ГБ)."
            return
        }
        whisperError = nil
        if !SpeechModels.gigaAM.isInstalled { settings.modelChoice = .quality }
        speech.refreshAvailability()
    }

    @ViewBuilder private func section(_ section: PreferencePage) -> some View {
        switch section {
        case .agent:
            GCard {
                GSettingRow("Обновлять память проектов", desc: "Голос будет извлекать решения и открытые вопросы из новых материалов через OpenRouter. Доступ определяется разрешениями всех проектов источника.", showTopDivider: false) {
                    Toggle("Обновлять память проектов", isOn: $settings.llmEnabled).labelsHidden().toggleStyle(.switch)
                }
            }
        case .models:
            speechModels
            VStack(alignment: .leading, spacing: 10) {
                GSectionHeader("Ответы агента")
                GCard {
                    GSettingRow("Модель OpenRouter", desc: "Для ответов, конспектов и памяти проекта с твоего разрешения.", showTopDivider: false) {
                        choice("Модель OpenRouter", $settings.generationModel, UISettings.GenerationModel.allCases) { $0.title }
                    }
                }
            }
            EmbeddingModelSettings()
        case .connections:
            GSectionHeader("OpenRouter")
            RouterCredential()
            TalkConnectionSettings(includeMeetings: !embedded)
        case .recording:
            if embedded { RecordingOptions() }
            GCard {
                GSettingRow("Автоматический конспект", desc: "Отправлять расшифровку целиком в OpenRouter, только если ты сам выбрал проекты встречи и все они разрешают обработку без запроса. В остальных случаях запроси конспект вручную.", showTopDivider: false) {
                    Toggle("Автоматический конспект", isOn: $settings.automaticSummaries).labelsHidden().toggleStyle(.switch)
                }
            }
        case .storage:
            GCard {
                GSettingRow("Сжимать старые записи", desc: "Аудио сохраняется без потери качества. Записи можно слушать и расшифровывать повторно.", showTopDivider: false) {
                    Toggle("Сжимать старые записи", isOn: $settings.archiveEnabled).labelsHidden().toggleStyle(.switch)
                }
                if settings.archiveEnabled {
                    GSettingRow("Возраст записей", desc: "Проверять при запуске и каждые шесть часов.") {
                        choice("Возраст записей", $settings.archiveDays, [30, 60, 90, 180, 365]) { "\($0) дн." }
                    }
                }
                GSettingRow("Сжать сейчас", desc: archiveRunResult ?? "Обработать подходящие записи всех проектов.") {
                    if archivingNow { ProgressView().controlSize(.small) }
                    else {
                        Button("Запустить") { runArchiveNow() }.buttonStyle(GhostButton())
                            .disabled(ProductionArchive.shared == nil)
                    }
                }
            }
        case .privacy:
            GCard {
                GSettingRow("Обработка в облаке", desc: "Для отправки вопросов и материалов в OpenRouter нужно разрешение проекта. Если источник общий, нужны разрешения всех его проектов.", showTopDivider: false) {
                    Button("Разрешения проектов") { showingPolicies = true }.buttonStyle(GhostButton())
                        .disabled(projects.projects.isEmpty || !projects.isReady)
                }
                ForEach(projects.projects) { project in
                    GSettingRow(projects.path(for: project.id)) {
                        Text(project.cloudPolicy.questionLabel).foregroundStyle(p.muted)
                    }
                }
            }.sheet(isPresented: $showingPolicies) {
                ProjectCloudSettings(projectIDs: Set(projects.projects.map(\.id)), initialID: nil)
                    .environmentObject(projects)
            }
            if projects.projects.isEmpty {
                Text("Здесь появятся проекты, к которым можно привязать записи.").foregroundStyle(p.muted)
            }
            Text("Диктовка и индексирование выполняются на этом Mac. Автоматические конспекты настраиваются в разделе «Запись встреч».")
                .foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
        default: EmptyView()
        }
    }
}

private struct RecordingOptions: View {
    @StateObject private var connection = TalkConnectionModel()
    var body: some View {
        TalkMeetingSettingsView(model: connection.meetingSettings)
    }
}

/// Do not copy an existing credential into the editor or read it on unrelated pages.
private struct RouterCredential: View {
    @Environment(\.palette) private var p
    @State private var draft = ""
    @State private var saved = false
    @State private var failure: String?
    @State private var confirmRemoval = false

    var body: some View {
        GCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("Ключ API").font(.system(size: 15))
                    Spacer(minLength: 4)
                    SecureField("Ключ OpenRouter", text: $draft,
                                prompt: Text(saved ? "••••••••••" : "Введите ключ"))
                        .textFieldStyle(.plain).padding(8)
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(p.fieldBorder))
                        .frame(minWidth: 120, maxWidth: 260)
                        .onSubmit { save() }
                }
                HStack(spacing: 10) {
                    Button("Сохранить") { save() }.buttonStyle(PrimaryButton())
                        .fixedSize().disabled(trimmed.isEmpty).opacity(trimmed.isEmpty ? 0.45 : 1)
                    if saved {
                        Button("Удалить ключ") { confirmRemoval = true }.buttonStyle(GhostButton()).fixedSize()
                    }
                    Text(saved ? "Ключ сохранён в связке ключей macOS." : "Ключ будет храниться в связке ключей macOS.")
                        .font(.system(size: 13)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
                }
                if let failure { Text(failure).foregroundStyle(p.danger) }
            }.padding(17)
        }.onAppear {
            do { saved = try Keychain.readChecked(account: Keychain.openRouterAccount)?.isEmpty == false }
            catch { failure = error.localizedDescription }
        }.confirmationDialog("Удалить ключ OpenRouter?", isPresented: $confirmRemoval) {
            Button("Удалить ключ", role: .destructive) { write(nil) }
            Button("Отмена", role: .cancel) { }
        }
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func save() { if !trimmed.isEmpty { write(Data(trimmed.utf8)) } }
    private func write(_ value: Data?) {
        do {
            try Keychain.writeChecked(value, account: Keychain.openRouterAccount)
            saved = value != nil
            draft = ""
            failure = nil
        } catch { failure = error.localizedDescription }
    }
}
