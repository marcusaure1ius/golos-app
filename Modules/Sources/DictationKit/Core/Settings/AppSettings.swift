import Foundation
import SwiftUI

/// Единственный источник пользовательских настроек, обёртки над @AppStorage.
@MainActor
final class AppSettings: ObservableObject {
    static var shared: AppSettings { DictationFeature.shared.appSettings }

    enum ThemeMode: String, CaseIterable, Identifiable {
        case auto, light, dark
        var id: String { rawValue }
        var title: String { ["auto":"Авто","light":"Светлая","dark":"Тёмная"][rawValue]! }
        var preferredColorScheme: ColorScheme? {
            switch self { case .auto: return nil; case .light: return .light; case .dark: return .dark }
        }
    }

    @AppStorage var themeMode: ThemeMode
    @AppStorage var holdMs: Int
    @AppStorage var doubleTapMs: Int
    @AppStorage var hotkeyKeycode: Int
    @AppStorage var deviceUid: String
    @AppStorage var noiseReduction: Bool
    @AppStorage var notifications: Bool
    @AppStorage var autolaunch: Bool
    @AppStorage var menuBarIcon: Bool
    @AppStorage var startSound: Bool
    @AppStorage var diagnostics: Bool
    @AppStorage var firstRun: Bool
    @AppStorage var onboardingSkipped: Bool
    @AppStorage var onboardingCompleted: Bool

    init(preferences: UserDefaults) {
        _themeMode = AppStorage(wrappedValue: .auto, "ui.themeMode", store: preferences)
        _holdMs = AppStorage(wrappedValue: 200, "hotkey.holdMs", store: preferences)
        _doubleTapMs = AppStorage(wrappedValue: 300, "hotkey.doubleTapMs", store: preferences)
        _hotkeyKeycode = AppStorage(wrappedValue: 0x3D, "hotkey.keycode", store: preferences)
        _deviceUid = AppStorage(wrappedValue: "", "audio.deviceUid", store: preferences)
        _noiseReduction = AppStorage(wrappedValue: false, "audio.noiseReduction", store: preferences)
        _notifications = AppStorage(wrappedValue: true, "ui.notifications", store: preferences)
        _autolaunch = AppStorage(wrappedValue: false, "ui.autolaunch", store: preferences)
        _menuBarIcon = AppStorage(wrappedValue: true, "ui.menuBarIcon", store: preferences)
        _startSound = AppStorage(wrappedValue: false, "ui.startSound", store: preferences)
        _diagnostics = AppStorage(wrappedValue: false, "privacy.diagnostics", store: preferences)
        _firstRun = AppStorage(wrappedValue: true, "ui.firstRun", store: preferences)
        _onboardingSkipped = AppStorage(wrappedValue: false, "ui.onboardingSkipped", store: preferences)
        _onboardingCompleted = AppStorage(wrappedValue: false, "ui.onboardingCompleted", store: preferences)
    }
}
