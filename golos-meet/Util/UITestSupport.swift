import Foundation
import os
import AppKit
import SwiftUI

/// Test-support hooks для XCUITest E-сценариев (issue #105). Активно только в
/// UI-test shell (`GOLOS_MEET_UI_E2E=1` при `GOLOS_MEET_TEST_MODE=1`):
/// хранилище изолировано во временном каталоге, детектор/спасение/очередь не
/// запускаются, рабочие данные пользователя не читаются и не изменяются.
@MainActor
enum UITestSupport {
    // SwiftUI can create the window before applicationDidFinishLaunching.
    // Resetting an already opened database leaves an unlinked SQLite handle.
    static func prepareStorage() -> Bool {
        guard AppRuntime.uiTestShell, !UnifiedRuntime.smoke else { return true }
        if ProcessInfo.processInfo.environment["GOLOS_MEET_UI_E2E_FRESH"] == "1" {
            UserDefaults().removePersistentDomain(forName: AppRuntime.requireProfile().preferencesDomain)
            do { try removeStorageContents() } catch { return false }
        }
        if ProcessInfo.processInfo.environment["GOLOS_MEET_UI_E2E_SEED"] == "import-errors" {
            return seedImportErrors()
        }
        if ProcessInfo.processInfo.environment["GOLOS_MEET_UI_E2E_SEED"] == "project" {
            return seedProject()
        }
        return true
    }

    /// Раннер XCUITest запускает приложение без UI-интента: SwiftUI не создаёт
    /// стартовое окно WindowGroup (NSApp.windows пуст даже при политике
    /// regular). Окно с тем же ProductionRootView создаётся явно — только в
    /// shell-режиме, над тем же изолированным хранилищем.
    static func presentWindowIfNeeded() {
        guard AppRuntime.uiTestShell else { return }
        guard NSApp.windows.allSatisfy({ $0.contentView == nil }) else { return }
        guard let library = AppLibraryState.shared.library else { return }
        // Окно обязано целиком помещаться на видимый экран: AX-клики по
        // элементам за пределами экрана молча не срабатывают.
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(1100, visible.width - 80)
        let height = min(820, visible.height - 80)
        let frame = NSRect(x: visible.midX - width / 2, y: visible.midY - height / 2,
                           width: width, height: height)
        let window = NSWindow(contentRect: frame,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Голос"
        if UnifiedRuntime.smoke {
            window.contentView = NSHostingView(rootView: UnifiedWorkspace(state: AppLibraryState.shared,
                                                                          projects: ProjectLibrary.shared)
                .defaultAppStorage(AppPreferences.current))
        } else {
            window.contentView = NSHostingView(rootView: ProductionRootView(library: library))
        }
        window.setFrameAutosaveName("golos-uitest-shell")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Полный сброс изолированного хранилища между прогонами сценария.
    private static func removeStorageContents() throws {
        let root = AppRuntime.testStorage
        let children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        for child in children { try FileManager.default.removeItem(at: child) }
    }

    /// Only for preparing the test host before SwiftUI opens its SQLite store.
    /// A thrown fixture error is a failure immediately, not a launch timeout.
    static func runSeed(_ work: @escaping @Sendable () async throws -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let succeeded = OSAllocatedUnfairLock(initialState: false)
        let task = Task.detached(priority: .userInitiated) {
            defer { done.signal() }
            do {
                try await work()
                succeeded.withLock { $0 = true }
            } catch {
                // Never log seed data or filesystem paths from the exception.
                return
            }
        }
        guard done.wait(timeout: .now() + 10) == .success else {
            task.cancel()
            return false
        }
        return succeeded.withLock { $0 }
    }

    /// Сидирование истории попыток импорта через принятый store (E-06, issue #101):
    /// терминальные строки в document_imports изолированной SQLite, включая старую
    /// запись с английским exception-текстом. UI больше не показывает историю
    /// попыток — сиды проверяют, что она не возвращается на экран.
    /// Синхронно на старте: сиды обязаны попасть в store до первого reload UI.
    private static func seedImportErrors() -> Bool {
        let store = ProjectStore(url: AppPaths.appSupport.appendingPathComponent("knowledge.sqlite"))
        let seeds: [(String, DocumentImportState, String)] = [
            ("scan-without-text-layer.pdf", .failed,
             DocumentExtractionError.noText.errorDescription ?? "В документе не найден текст."),
            ("notes.docx", .cancelled, "Импорт отменён."),
            ("report.pdf", .interrupted,
             "Импорт был прерван. Выберите файл и импортируйте его снова."),
            ("legacy.pdf", .failed,
             "The operation couldn't be completed. (TextRecognition.CRImageReaderError error 1.)")
        ]
        return runSeed {
            for (filename, state, message) in seeds {
                let id = UUID()
                try await store.startImport(id: id, filename: filename, targetID: nil, state: state)
                try await store.updateImport(id: id, state: state, message: message)
            }
        }
    }

    /// Сидирование проекта через принятый store (E-04, #113/#123): проект
    /// «Альфа» в изолированной SQLite, чтобы проверить проектный вход
    /// «Вопросы» → Агент с предзаполненным контекстом. Синхронно на старте —
    /// до первого reload UI.
    private static func seedProject() -> Bool {
        let store = ProjectStore(url: AppPaths.appSupport.appendingPathComponent("knowledge.sqlite"))
        return runSeed {
            _ = try await store.createProject(name: "Альфа")
        }
    }
}
