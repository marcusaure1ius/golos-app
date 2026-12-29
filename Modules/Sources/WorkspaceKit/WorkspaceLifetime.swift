import AppKit
import UniformTypeIdentifiers

/// A single main window may disappear while the menu-bar app keeps running.
/// Hold an unsaved session in memory. Never write a shadow copy of the user's
/// attachments on disk without letting them choose its location.
@MainActor
final class WorkspaceLifetime {
  static let shared = WorkspaceLifetime()
  private weak var active: Library?
  private var retained: [URL?: Library] = [:]
  private var profile: URL?
  private var quitting = false
  private let refreshInterval: Duration
  private var folderUpdates: Task<Void, Never>?
  private weak var watching: Library?

  init(refreshInterval: Duration = .seconds(10)) {
    self.refreshInterval = refreshInterval
  }

  deinit { folderUpdates?.cancel() }

  /// Closing the main window leaves the quick composer running. Its project
  /// must keep following linked folders until the user quits or switches profile.
  private func followFolders(in library: Library?) {
    guard watching !== library || (library == nil && folderUpdates != nil) else { return }
    folderUpdates?.cancel()
    folderUpdates = nil
    watching = library
    guard let library else { return }
    folderUpdates = Task { @MainActor [weak library, refreshInterval] in
      while !Task.isCancelled, library != nil {
        if library?.projects.contains(where: { $0.folders.contains { !$0.paused } }) == true {
          await library?.refreshFolders()
        }
        if library?.projects.contains(where: { $0.constance?.periodic == true }) == true {
          await library?.refreshBoards()
        }
        await library?.runDueAutomations()
        await library?.refreshInsights()
        do { try await Task.sleep(for: refreshInterval) } catch { return }
      }
    }
  }


  func open(at location: URL?, load: () -> Library) -> Library {
    let library: Library
    if let previous = retained.removeValue(forKey: location),
       previous.hasCurrentFile || !previous.safeToRelease() {
      library = previous
    } else {
      library = load()
    }
    appear(library, at: location)
    return library
  }

  func appear(_ library: Library, at location: URL?) {
    if retained[location] === library { retained[location] = nil }
    active = library
    profile = location
    if !quitting { followFolders(in: library) }
  }

  func close(_ library: Library) {
    guard active === library else { return }
    for project in library.projects { project.stopInactiveAgents(leaving: true) }
    if !quitting {
      let saved = library.safeToRelease()
      // Quick questions and running local answers belong to the app, not
      // the lifetime of a visible SwiftUI window.
      if !saved || (!library.blocked && library.quick != nil) { retained[profile] = library }
    }
    active = nil
    followFolders(in: quitting ? nil : retained[profile])
  }

  var quickWhenHidden: QuickController? {
    guard let library = active ?? retained[profile], library.hasCurrentFile,
          !library.busy, !library.creating, !library.m.modal else { return nil }
    return library.quick
  }

  static func readyForUpdate() -> Bool {
    let sessions = Array(shared.retained.values) + [shared.active].compactMap { $0 }
    return sessions.allSatisfy { !$0.m.importing && $0.m.responding == nil && !$0.projects.contains(where: \.synchronizing) && $0.safeToRelease() }
  }

  func mayQuit(confirm: (Library) -> Bool) -> Bool {
    if quitting { return true }
    let sessions = Array(retained.values) + [active].compactMap { $0 }
    for item in sessions where !item.safeToRelease() {
      guard confirm(item) else { return false }
    }
    quitting = true
    followFolders(in: nil)
    return true
  }
}

extension Library {
  func recoveryPanel() -> NSSavePanel {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "Чаты и задачи Голоса.json"
    panel.allowedContentTypes = [.json]
    panel.message = "Копия содержит чаты, задачи и локальные материалы. Выбери новое имя файла."
    return panel
  }

  func confirmExit() -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    if busy {
      alert.messageText = "Проект ещё сохраняется"
      alert.informativeText = "Дождись завершения операции и повтори выход."
      alert.addButton(withTitle: "Вернуться")
      alert.runModal()
      return false
    }
    alert.alertStyle = .warning
    alert.messageText = "Сохранить копию изменений перед выходом?"
    alert.informativeText = externalChange
      ? "Файл чатов и задач изменился в другом окне. Без копии последние правки из этого окна потеряются."
      : "Не удалось сохранить чаты и задачи. Выбери другую папку для копии или вернись в приложение."
    alert.addButton(withTitle: "Сохранить копию…")
    alert.addButton(withTitle: "Отмена").keyEquivalent = "\u{1b}"
    alert.addButton(withTitle: "Выйти без сохранения").hasDestructiveAction = true
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      let panel = recoveryPanel()
      guard panel.runModal() == .OK, let url = panel.url else { return false }
      do {
        try exportUnsaved(to: url)
        return true
      } catch {
        let failure = NSAlert()
        failure.messageText = "Не удалось записать копию"
        failure.informativeText = "Выбери другое имя или папку. Изменения остались в открытом окне."
        failure.runModal()
        return false
      }
    case .alertThirdButtonReturn: return true
    default: return false
    }
  }
}

extension WorkspaceAction {
  /// Called before stopping the recording and indexing services. Cancellation
  /// must leave the app operational, including when only its menu bar is open.
  @MainActor public static func readyForUpdate() -> Bool { WorkspaceLifetime.readyForUpdate() }

  @MainActor public static func mayQuit() -> Bool {
    let allowed = WorkspaceLifetime.shared.mayQuit { $0.confirmExit() }
    if !allowed { show() }
    return allowed
  }
}
