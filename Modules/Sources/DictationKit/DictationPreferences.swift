import SwiftUI
import AVFoundation

public typealias DictationMenuBuilder = @MainActor (String, Binding<String>, [String], @escaping (String) -> String) -> AnyView
extension EnvironmentValues {
    @Entry var dictationMenu: DictationMenuBuilder? = nil
}

/// Common settings rows for feature-specific bindings from the host.
public struct SettingsSwitchGroup: View {
    @Environment(\.colorScheme) private var scheme
    private let rows: [(String, Binding<Bool>)]
    public init(_ rows: [(String, Binding<Bool>)]) { self.rows = rows }
    public var body: some View {
        let palette = Palette.of(scheme)
        GCard {
            ForEach(rows.indices, id: \.self) { index in
                let (title, selection) = rows[index]
                GSettingRow(title, showTopDivider: index != 0) {
                    Toggle(title, isOn: selection).labelsHidden().toggleStyle(.switch).tint(palette.accent)
                }
            }
        }.environment(\.palette, palette)
    }
}

public struct DictationPreferences: View {
    /// Local NSEvent monitors have no guaranteed order. The host window must
    /// give the shortcut recorder the first chance to consume Escape.
    @MainActor public static func cancelShortcutCapture() -> Bool {
        guard let active = HotkeyCaptureModel.active, active.isCapturing else { return false }
        active.stop()
        return true
    }

    let section: String
    private let menu: DictationMenuBuilder
    public init(section: String, menu: @escaping DictationMenuBuilder) {
        self.section = section
        self.menu = menu
    }
    @Environment(\.colorScheme) private var scheme
    @State private var coordinator: AppCoordinator?
    @State private var checked = false
    public var body: some View {
        Group {
            if section == "general" || section == "notifications" {
                GeneralPane(section: section).environment(\.palette, Palette.of(scheme))
            } else if let coordinator {
                Group {
                    switch section {
                    case "microphone": MicrophonePane()
                    case "hotkeys": HotkeysPane()
                    case "dictionary": DictionaryPane()
                    case "history": HistoryPane()
                    case "stats": StatsPane()
                    default: Readiness()
                    }
                }.environmentObject(coordinator).environment(\.palette, Palette.of(scheme))
            } else if checked {
                VStack(spacing: 12) {
                    Text("Заверши запись встречи или закрой отдельную копию «Голоса».")
                    Button("Проверить снова") { load() }.buttonStyle(GhostButton())
                }
            } else { ProgressView() }
        }.environment(\.dictationMenu, menu)
         .onAppear { if section != "general" && section != "notifications" { load() } }
    }
    private func load() {
        coordinator = DictationFeature.shared.preferencesCoordinator()
        checked = true
    }
}

struct Readiness: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @ObservedObject private var feature = DictationFeature.shared
    @Environment(\.palette) private var p
    @State private var refresh = 0
    private var isolated: Bool { DictationFeature.shared.isIsolated }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            GCard {
                GSettingRow("Микрофон", desc: "Для голосового ввода в чате и быстрой панели.", showTopDivider: false) {
                    switch isolated ? .notDetermined : Permissions.microphoneStatus() {
                    case .authorized: granted
                    case .notDetermined:
                        Button("Разрешить") {
                            guard !isolated else { return }
                            Permissions.requestMicrophone { _ in refresh += 1 }
                        }
                    default:
                        Button("Открыть настройки") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
            GSectionHeader("Диктовка в других приложениях",
                           desc: "Горячую клавишу можно изменить в разделе «Сочетания клавиш».")
            GCard {
                GSettingRow("Запуск с клавиатуры",
                            desc: feature.globalShortcutEnabled
                                ? "Удерживай клавишу, пока говоришь, или нажми её дважды для старта и остановки."
                                : "Микрофон в чате и быстрой панели работает независимо.",
                            showTopDivider: false) {
                    Toggle("Запуск с клавиатуры", isOn: Binding(get: { feature.globalShortcutEnabled },
                                                                set: { feature.setGlobalShortcut($0) }))
                        .labelsHidden().toggleStyle(.switch).tint(p.accent)
                        .accessibilityLabel("Запуск диктовки с клавиатуры")
                }
                GSettingRow("Мониторинг ввода", desc: "Позволяет распознать нажатие выбранной клавиши.") {
                    if !isolated && Permissions.inputMonitoringGranted() { granted }
                    else {
                        Button("Настроить") { if !isolated { Permissions.openInputMonitoringSettings() } }
                            .accessibilityLabel("Настроить мониторинг ввода")
                    }
                }
                GSettingRow("Универсальный доступ", desc: "Позволяет вставлять распознанный текст.") {
                    if !isolated && Permissions.accessibilityGranted() { granted }
                    else {
                        Button("Настроить") { if !isolated { Permissions.openAccessibilitySettings() } }
                            .accessibilityLabel("Настроить универсальный доступ")
                    }
                }
            }
            if feature.globalShortcutEnabled, let issue = coordinator.permissionIssue {
                Text(issue).foregroundStyle(p.danger).font(.system(size: 13))
            }
            if isolated { Text("В тестовой копии запись и запрос разрешений отключены.").foregroundStyle(.secondary) }
        }
        .buttonStyle(GhostButton()).disabled(isolated)
        .id(refresh).onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !isolated else { return }
            coordinator.startHotkeysIfNeeded()
            refresh += 1
        }
    }
    private var granted: some View {
        Label("Разрешено", systemImage: "checkmark").font(.system(size: 13)).foregroundStyle(.secondary)
    }
}
