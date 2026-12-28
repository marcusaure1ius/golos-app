import AppKit
import SwiftUI

@MainActor
final class HotkeyCaptureModel: ObservableObject {
    private(set) static weak var active: HotkeyCaptureModel?
    @Published var captured: Int? = nil
    @Published var isCapturing: Bool = false
    @Published private(set) var notice: String?
    private weak var manager: HotkeyManager?

    private var monitor: Any?

    func start(pausing manager: HotkeyManager?) {
        guard !isCapturing else { return }
        Self.active?.stop()
        Self.active = self
        self.manager = manager
        manager?.pause(true)
        notice = nil
        isCapturing = true
        captured = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            let keycode = Int(event.keyCode)
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
            MainActor.assumeIsolated { self.receive(keycode, flags: flags) }
            return nil
        }
    }

    func receive(_ keycode: Int, flags: CGEventFlags) {
        guard isCapturing else { return }
        if keycode == 53 { stop(); return }
        guard HotkeyManager.modifierFlag(forKeycode: Int64(keycode)) != nil else {
            notice = "Выбери ⌥, ⌃, ⇧ или ⌘. Для отмены нажми Escape."
            return
        }
        guard HotkeyManager.pressed(Int64(keycode), flags: flags) else { return }
        captured = keycode
        stop()
    }

    func stop() {
        if Self.active === self { Self.active = nil }
        manager?.pause(false)
        manager = nil
        notice = nil
        isCapturing = false
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
    }
}

enum DictationModifier: Int, CaseIterable {
    case rightOption = 0x3D, leftOption = 0x3A
    case rightControl = 0x3E, leftControl = 0x3B
    case rightShift = 0x3C, leftShift = 0x38
    case rightCommand = 0x36, leftCommand = 0x37

    var title: String {
        switch self {
        case .rightOption: return "⌥ справа"
        case .leftOption: return "⌥ слева"
        case .rightControl: return "⌃ справа"
        case .leftControl: return "⌃ слева"
        case .rightShift: return "⇧ справа"
        case .leftShift: return "⇧ слева"
        case .rightCommand: return "⌘ справа"
        case .leftCommand: return "⌘ слева"
        }
    }
}

struct HotkeysPane: View {
    @ObservedObject var settings: AppSettings = .shared
    @EnvironmentObject var coordinator: AppCoordinator
    @StateObject private var capture = HotkeyCaptureModel()
    @State private var inUse = false
    @Environment(\.palette) var p

    @Environment(\.dictationMenu) private var menu
    @ObservedObject private var feature = DictationFeature.shared
    private var instructions: String {
        if let notice = capture.notice { return notice }
        if capture.isCapturing { return "Нажми левую или правую ⌥, ⌃, ⇧ или ⌘. Для отмены нажми Escape." }
        if !feature.globalShortcutEnabled { return "Запуск с клавиатуры выключен. Включить его можно в разделе «Диктовка»." }
        return "Клавиша работает в любом приложении."
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if menu == nil {
                    Text("Сочетания клавиш")
                        .font(.system(size: 24))
                        .tracking(-0.3)
                        .foregroundStyle(p.ink)
                        .padding(.bottom, 28)
                }
                GSectionHeader("Диктовка", desc: instructions)
                    .padding(.bottom, 10)
                GCard {
                    GSettingRow("Клавиша диктовки",
                                desc: "Удерживай, пока говоришь. Двойное нажатие начинает или завершает запись без удержания.",
                                showTopDivider: false) {
                        HStack(spacing: 8) {
                            if capture.isCapturing {
                                GKbd("Жду клавишу…")
                            } else if let menu {
                                menu("Клавиша диктовки",
                                     Binding(get: { String(settings.hotkeyKeycode) },
                                             set: { if let code = Int($0) { choose(code) } }),
                                     DictationModifier.allCases.map { String($0.rawValue) }) {
                                    (Int($0).flatMap(DictationModifier.init(rawValue:)) ?? .rightOption).title
                                }
                            } else {
                                GKbd((DictationModifier(rawValue: settings.hotkeyKeycode) ?? .rightOption).title)
                            }
                            Button(capture.isCapturing ? "Отмена" : "Нажать клавишу") {
                                if capture.isCapturing {
                                    capture.stop()
                                } else {
                                    capture.start(pausing: coordinator.hotkeys)
                                }
                            }
                            .buttonStyle(GhostButton())
                        }.fixedSize()
                    }
                }
                .padding(.bottom, 24)

                // Секция: Тайминги
                GSectionHeader("Интервалы нажатий")
                    .padding(.bottom, 10)

                GCard {
                    GSettingRow("Минимальное время удержания",
                                showTopDivider: false) {
                        if let menu {
                            menu("Минимальное время удержания", Binding(get: { String(settings.holdMs) },
                                set: { if let ms = Int($0) { settings.holdMs = ms } }),
                                [150, 200, 300].map(String.init)) { $0 + " мс" }
                        } else {
                        Menu {
                            Button("150 мс") { settings.holdMs = 150 }
                            Button("200 мс") { settings.holdMs = 200 }
                            Button("300 мс") { settings.holdMs = 300 }
                        } label: {
                            GSelectLabel("\(settings.holdMs) мс")
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        }
                    }
                    GSettingRow("Окно двойного нажатия") {
                        if let menu {
                            menu("Окно двойного нажатия", Binding(get: { String(settings.doubleTapMs) },
                                set: { if let ms = Int($0) { settings.doubleTapMs = ms } }),
                                [200, 300, 500].map(String.init)) { $0 + " мс" }
                        } else {
                        Menu {
                            Button("200 мс") { settings.doubleTapMs = 200 }
                            Button("300 мс") { settings.doubleTapMs = 300 }
                            Button("500 мс") { settings.doubleTapMs = 500 }
                        } label: {
                            GSelectLabel("\(settings.doubleTapMs) мс")
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        }
                    }
                }
            }
            .padding(.horizontal, 56)
            .padding(.top, menu == nil ? 38 : 8).padding(.bottom, 32)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .disabled(inUse)
        .onReceive(coordinator.dictation.$state) { state in
            inUse = state != .idle
            if inUse { capture.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            capture.stop()
        }
        .onDisappear { capture.stop() }
        .onChange(of: capture.captured) { _, keycode in
            if let keycode { choose(keycode) }
        }
        .onChange(of: settings.holdMs) { updateShortcut() }
        .onChange(of: settings.doubleTapMs) { updateShortcut() }
    }

    private func choose(_ keycode: Int) {
        guard !inUse, DictationModifier(rawValue: keycode) != nil else { return }
        settings.hotkeyKeycode = keycode
        updateShortcut()
    }

    private func updateShortcut() {
        coordinator.hotkeys?.updateBinding(keycode: Int64(settings.hotkeyKeycode),
                                           holdMs: settings.holdMs, doubleTapMs: settings.doubleTapMs)
    }
}
