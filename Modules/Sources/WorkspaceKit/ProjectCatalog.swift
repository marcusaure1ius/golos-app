import Foundation

/// The host owns the SQLite project catalogue. Chat state uses the same stable
/// UUID and never guesses ownership from the display name or project path.
public struct WorkspaceCatalog {
  public enum Change: Equatable {
    case create(UUID, String), rename(UUID, String), remove(UUID)
  }
  let apply: @MainActor (Change) async throws -> [WorkspaceProject]
  public init(apply: @escaping @MainActor (Change) async throws -> [WorkspaceProject]) {
    self.apply = apply
  }
}

extension Model {
  static func empty(name: String, id: UUID = UUID()) -> Model {
    let item = Model()
    item.uid = id
    item.name = name
    item.demo = false
    item.work = []
    item.threads = [.init(id: 0, title: "Новый чат", question: "", answer: "")]
    item.letters = []
    item.tabs = [.tasks]
    item.pane = .tasks
    item.right = false
    return item
  }

  func link(_ project: WorkspaceProject) {
    guard !demo, uid == project.id else { return }
    name = project.name
    localName = project.localName
    linked = true
    wasLinked = true
  }
}

extension Library {
  /// Keep the sidebar usable during a transient reload. A missing catalogue
  /// never grants access to the previous owner, or recreates a deleted UUID.
  func synchronize(_ rows: [WorkspaceProject]) {
    catalogReady = true
    if !busy, !blocked, let id = pendingDeletion, reserveCatalogWrite() {
      defer { releaseCatalogWrite() }
      // Crash recovery between the SQLite commit and JSON replacement. A
      // failed/unknown catalogue must never be interpreted as an empty one.
      pendingDeletion = nil
      if !rows.contains(where: { $0.id == id }), let owner = projects.first(where: { $0.uid == id }) {
        finishDeletion(owner)
      }
      persist()
    }
    catalogRows = rows
    retryRetiredKeys()
    let index = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for item in projects + archived {
      if let match = index[item.uid] { item.link(match) }
      else { item.linked = false }
      item.availableDocuments = item.linked ? documentIndex[item.uid] ?? [] : []
    }
    guard !busy, !blocked else { return }
    let known = Set((projects + archived).map(\.uid))
    for row in rows where !known.contains(row.id) {
      let item = Model.empty(name: row.name, id: row.id)
      item.link(row)
      wire(item)
      projects.append(item)
    }
    if isStartPage && projects.count > 1 {
      if active == 0, m.isPristine, !creating, !m.modal, !m.settings, m.material == nil {
        let first = projects[0]
        move(1)
        remove(first)
      }
      isStartPage = false
    }
  }

  func catalogueUnavailable() {
    catalogReady = false
    for project in projects {
      project.linked = false
      project.availableDocuments = []
    }
  }

  func projectLabel(_ item: Model) -> String {
    let repeated = (projects + archived).contains {
      $0 !== item && $0.name.localizedCaseInsensitiveCompare(item.name) == .orderedSame
    }
    return repeated ? item.name + " · " + item.uid.uuidString.prefix(6) : item.name
  }

  func conflict(_ name: String, except item: Model?, creating id: UUID? = nil) -> Bool {
    if let item, name == (item.localName ?? item.name) { return false }
    let parent = catalogRows.first(where: { $0.id == item?.uid })?.parentID
    if catalogRows.contains(where: {
      $0.id != item?.uid && $0.id != id && $0.parentID == parent && $0.localName.localizedCaseInsensitiveCompare(name) == .orderedSame
    }) { return true }
    return parent == nil && (projects + archived).contains {
      $0 !== item && !$0.wasLinked && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
    }
  }

  private func canModify(_ item: Model?) -> Bool {
    guard !busy, !blocked else { return false }
    guard catalog == nil || item?.demo == true || catalogReady else {
      m.warning = "Дождись загрузки библиотеки. Пока она недоступна, чаты и задачи останутся на месте."
      return false
    }
    return true
  }

  private func refreshed() {
    busy = false
    if catalogReady { synchronize(catalogRows) }
  }

  @discardableResult
  func saveProject(_ title: String, _ note: String) async -> Model? {
    let clean = title.clean
    guard canModify(editing), !clean.isEmpty, clean.count <= 200, !clean.contains("\0"),
          !conflict(clean, except: editing) else { return nil }
    let owner = editing
    let id = owner?.uid ?? UUID()
    guard reserveCatalogWrite() else { return nil }
    busy = true
    defer { releaseCatalogWrite(); refreshed() }
    if let catalog, owner?.demo != true {
      do {
        let action: WorkspaceCatalog.Change = owner?.wasLinked == true
          ? .rename(id, clean) : .create(id, clean)
        let rows = try await catalog.apply(action)
        guard let row = rows.first(where: { $0.id == id }) else {
          m.warning = "Проект не найден в библиотеке. Обнови список проектов."
          return nil
        }
        catalogRows = rows
        if let owner {
          owner.link(row)
          owner.about = note.clean
          creating = false
          persist()
          return owner
        }
      } catch {
        m.warning = error.localizedDescription
        return nil
      }
    }
    create(clean, note.clean, id: id)
    let result = owner ?? m
    if let row = catalogRows.first(where: { $0.id == id }) { result.link(row) }
    persist()
    return result
  }

  /// Older local chats acquire a catalogue entry only when their user first
  /// opens project materials. No recording is copied and no policy is inherited.
  func connectIfNeeded(_ owner: Model, destination: WorkspaceDestination) async {
    guard canModify(owner), let catalog, !owner.demo, !owner.linked, m === owner else { return }
    guard !owner.wasLinked else {
      owner.warning = "Проект недоступен в библиотеке. Локальные чаты и задачи сохранены."
      return
    }
    guard reserveCatalogWrite() else { return }
    busy = true
    defer { releaseCatalogWrite(); refreshed() }
    do {
      let collision = catalogRows.contains { $0.parentID == nil && $0.localName.localizedCaseInsensitiveCompare(owner.name) == .orderedSame }
      let title = collision ? String(owner.name.prefix(186)) + " · " + owner.uid.uuidString.prefix(6) : owner.name
      let rows = try await catalog.apply(.create(owner.uid, String(title)))
      catalogRows = rows
      guard let row = rows.first(where: { $0.id == owner.uid }) else { return }
      owner.link(row)
      persist()
      if m === owner { owner.browse(destination) }
    } catch { owner.warning = error.localizedDescription }
  }

  func archive(_ item: Model) {
    guard !busy, !blocked, pendingDeletion == nil, projects.contains(where: { $0 === item }) else { return }
    archived.append(item)
    remove(item)
    persist()
  }

  func restoreProject(_ item: Model) {
    guard !busy, !blocked, pendingDeletion == nil, let i = archived.firstIndex(where: { $0 === item }) else { return }
    let placeholder = isStartPage && m.isPristine ? m : nil
    isStartPage = false
    archived.remove(at: i)
    wire(item)
    projects.append(item)
    move(projects.count - 1)
    if let placeholder { remove(placeholder) }
    if catalogReady { synchronize(catalogRows) }
    persist()
  }

  func deleteProject(_ owner: Model) async {
    guard canModify(owner), projects.contains(where: { $0 === owner }) else { return }
    guard !owner.synchronizing else { m.warning = "Дождись синхронизации задач."; return }
    guard reserveCatalogWrite() else { return }
    busy = true
    defer { releaseCatalogWrite(); refreshed() }
    if owner.wasLinked, let catalog {
      // Durably remember intent before touching the second store. If SQLite
      // rejects the operation, the chat snapshot and the source stay intact.
      pendingDeletion = owner.uid
      guard persist() else { pendingDeletion = nil; return }
      do {
        catalogRows = try await catalog.apply(.remove(owner.uid))
        pendingDeletion = nil
      } catch {
        pendingDeletion = nil
        persist()
        m.warning = error.localizedDescription
        return
      }
    }
    finishDeletion(owner)
    if persist() { cleanRetiredKeys(at: .now) }
  }

  private func finishDeletion(_ owner: Model) {
    if let identity = owner.constance?.config.credential, identity.project == owner.uid,
       !retiredKeys.contains(identity) {
      retiredKeys.append(identity)
    }
    remove(owner)
  }

  /// Retry under the same writer lease used for the catalogue. Never let a
  /// stale window, an offline catalogue or an exported copy delete credentials.
  func retryRetiredKeys(at now: Date = .now) {
    guard !retiredKeys.isEmpty, !busy, !blocked, pendingDeletion == nil,
          catalog == nil || catalogReady,
          now.timeIntervalSince(lastKeyCleanup ?? .distantPast) >= 300,
          reserveCatalogWrite() else { return }
    defer { releaseCatalogWrite() }
    if persist() { cleanRetiredKeys(at: now) }
  }

  private func cleanRetiredKeys(at now: Date) {
    guard !retiredKeys.isEmpty, let vault = knowledge?.constance else { return }
    let live = Set((projects + archived).map(\.uid) + catalogRows.map(\.id))
    let active = Set((projects + archived).compactMap { $0.constance?.config.account })
    let notify = lastKeyCleanup == nil
    lastKeyCleanup = now
    let pending = retiredKeys
    retiredKeys = pending.filter { identity in
      // A restored connection supersedes any pending cleanup of its account.
      guard !active.contains(identity.account) else { return false }
      guard !live.contains(identity.project) else { return true }
      do { try vault.write(nil, identity.account); return false }
      catch { return true }
    }
    if retiredKeys != pending { persist() }
    if notify && !retiredKeys.isEmpty {
      m.warning = "Не удалось удалить ключ Constance. Голос повторит попытку, когда Связка ключей станет доступна."
    }
  }
}

extension Model {
  var isPristine: Bool {
    automation == AutomationBook() && constance == nil && priorBoards.isEmpty && !demo && !wasLinked && !importing && draftTask.isEmpty && !adding && about.isEmpty && threads.count == 1 &&
      quickDraft.isEmpty && !threads[0].pinned && threads[0].title == "Новый чат" && threads[0].alertText == nil &&
      threads[0].messages.isEmpty &&
      threads[0].question.isEmpty && threads[0].draft.isEmpty && threads[0].attachments.isEmpty && work.isEmpty && docs.isEmpty && meetings.isEmpty &&
      folders.isEmpty && letters.isEmpty
  }
}
