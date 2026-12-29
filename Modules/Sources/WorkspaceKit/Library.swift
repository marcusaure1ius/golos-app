import AppKit
import CryptoKit
import SwiftUI

struct Attachment: Codable, Hashable {
  var kind: Detail
  var name: String
  var url: URL?
  var taskID: Int?
  var meetingID: UUID?
  var recordingID: String?
  var document: WorkspaceDocument?
  var localRevision: UUID?
  var ownerID: UUID?
  init(_ doc: LocalDoc) {
    self.init(doc.url)
    localRevision = doc.revision
  }
  var fromIndex: Bool { url != nil && (localRevision != nil || segmentKey?.hasPrefix("text#") == true) }
  func refers(to doc: LocalDoc) -> Bool {
    url == doc.url && localRevision != nil && localRevision == doc.revision
  }
  enum Identity: Hashable, Codable {
    case task(Int, UUID?), taskList(UUID?), manual(UUID), recording(String), document(UUID, UUID), file(URL), sample(Detail)
  }
  var identity: Identity {
    if let id = taskID { return .task(id, ownerID) }
    if kind == .tasks { return .taskList(ownerID) }
    if let id = meetingID { return .manual(id) }
    if let id = recordingID { return .recording(id) }
    if let doc = document { return .document(doc.id, doc.version) }
    if let url { return .file(url) }
    return .sample(kind)
  }
  /// Selection of an entire source admits any of its passages. A pinned
  /// excerpt never grants access to adjacent paragraphs of the same file.
  func includesPassage(_ source: Attachment) -> Bool {
    identity == source.identity && (segmentKey == nil || segmentKey == source.segmentKey)
      && (recordingDigest == nil || recordingDigest == source.recordingDigest)
      && (recordingFragment == nil || recordingFragment == source.recordingFragment)
      && (recordingRange == nil || recordingRange == source.recordingRange)
      && (localRevision == nil || localRevision == source.localRevision)
  }
  var segmentKey: String?
  // Optional for compatibility with old chats. A timestamp alone is not
  // enough to bind a new manual note after the transcript was regenerated.
  var recordingDigest: String?
  // Transient token for a pending answer / palette hit. Persisted history
  // uses the content digest above to locate the original utterance.
  var transcriptRevision: String?
  // When a long utterance was found through the index, open its matched
  // excerpt instead of arbitrarily selecting the first 1,200 characters.
  var recordingFragment: String?
  var recordingRange: TranscriptRange?
  // Preserve the position without saving another copy of a document in chat.
  var documentHighlight: DocumentHighlight?
  init(_ recording: WorkspaceRecording, line: WorkspaceLine, revision: String? = nil) {
    self.init(recording, stamp: line.time, key: line.key)
    transcriptRevision = revision
    recordingDigest = WorkspaceMemory.lineDigest(line.text)
  }
  init(_ recording: WorkspaceRecording, stamp: String? = nil, key: String? = nil) {
    segmentKey = key
    kind = .meeting
    recordingID = recording.id
    self.stamp = stamp
    name = recording.name + (stamp.map { " · " + $0 } ?? "")
  }
  var stamp: String?
  static func talk(_ time: String) -> Self {
    var a = Self(.meeting)
    a.stamp = time
    a.name += " · " + time
    return a
  }
  init(_ entry: Minutes) {
    kind = .meeting
    name = entry.name
    meetingID = entry.id
  }
  init(_ d: Detail) {
    kind = d
    name = d.title
  }
  init(_ file: URL) {
    kind = .file
    name = file.lastPathComponent
    url = file
  }
  init(_ t: Work) {
    kind = .task
    name = t.name
    taskID = t.id
  }
  var label: String {
    if document != nil { return "Документ" }
    return kind == .file
      ? (url?.pathExtension.uppercased().isEmpty == false
        ? url!.pathExtension.uppercased() : "Файл") : kind.rawValue
  }
}
struct Notice: Codable, Identifiable {
  var id = UUID()
  var title: String, text: String, source: Detail
  var read = false
  var dismissed = false
  static var samples: [Notice] {
    [
      .init(
        title: "Схема расходится с решением команды",
        text:
          "В документе осталась ночная выгрузка. На встрече решили считать признаки при каждом платеже. Открыть место, где это обсуждали?",
        source: .meeting),
      .init(
        title: "Какой период взять для расчёта?",
        text:
          "Ты обещал уточнить окно наблюдения. В задаче пока нет количества дней. Хочешь добавить его в описание?",
        source: .task),
      .init(
        title: "Проверка выборки к пятнице",
        text: "Антон подтвердил срок. Я нашёл три шага в задаче по схеме расчёта.", source: .task,
        read: true),
    ]
  }
}
struct ProjectData: Codable {
  var automation: AutomationBook?
  var constance: ConstanceReplica?
  var priorBoards: [ConstanceReplica]?
  var wasLinked: Bool?
  var quickDraft: String?
  var pendingTask: TaskDraft?
  var uid: UUID, name: String, about: String, demo: Bool
  var work: [Work], threads: [Conversation], docs: [LocalDoc], letters: [Notice]
  var folders: [LinkFolder]?
  var meetings: [Minutes]?
  var length: String?
  var high: Int?
  var current: Int
  @MainActor init(_ m: Model) {
    uid = m.uid
    wasLinked = m.wasLinked
    automation = m.automation == AutomationBook() ? nil : m.automation
    constance = m.constance
    priorBoards = m.priorBoards.isEmpty ? nil : m.priorBoards
    quickDraft = m.quickDraft.isEmpty ? nil : m.quickDraft
    name = m.name
    about = m.about
    demo = m.demo
    work = m.work
    pendingTask = m.adding && m.taskDraft.hasContent ? m.taskDraft : nil
    threads = m.threads
    docs = m.docs
    letters = m.letters
    folders = m.folders
    meetings = m.meetings
    length = m.length
    high = m.high
    current = m.current
  }
  @MainActor func restore() -> Model {
    let m = Model()
    m.length = length == "Кратко" ? "Кратко" : "Обычно"
    m.uid = uid
    m.wasLinked = wasLinked ?? false
    if let automation, automation.runs.allSatisfy({ $0.project == uid }) { m.automation = automation }
    if constance?.config.project == uid { m.constance = constance }
    m.priorBoards = (priorBoards ?? []).filter { $0.config.project == uid && !$0.active }
    m.quickDraft = quickDraft ?? ""
    m.name = name
    m.about = about
    m.demo = demo
    m.work = work.map { task in
      var saved = task
      saved.due = TaskDeadline.freeze(task.due)
      return saved
    }
    if let pendingTask {
      m.taskDraft = pendingTask
      m.adding = true
    }
    m.threads = threads
    m.folders = folders ?? []
    m.meetings = meetings ?? []
    m.high = high ?? (work.map(\.id).max() ?? 0)
    for i in m.threads.indices {
      m.threads[i].id = i
      m.restoreDraftContext(at: i)
      if m.threads[i].token == nil { m.threads[i].token = UUID() }
      for j in m.threads[i].messages.indices where m.threads[i].messages[j].status?.pending == true {
        m.threads[i].messages[j].status = .stopped
        m.threads[i].messages[j].answer = "Запрос прерван при закрытии приложения."
        m.threads[i].messages[j].detail = nil
      }
      if demo && i < 4 && high == nil && !threads[i].question.isEmpty {
        m.threads[i].topic = [24, 25, 26, 23][i]
      }
      if m.threads[i].title == "Новый диалог" && m.threads[i].messages.isEmpty {
        m.threads[i].title = "Новый чат"
      }
      if demo {
        for j in threads[i].messages.indices {
          let reply = threads[i].messages[j]
          guard reply.files.isEmpty, reply.citations.allSatisfy({ $0.kind == .meeting && $0.meetingID == nil }) else { continue }
          let legacy = "На встрече решили считать признаки при каждом платеже. Антон проверит выборку к пятнице. Тебе осталось уточнить окно наблюдения."
          let plain = reply.answer.replacingOccurrences(of: "**", with: "")
          let short = "Признаки считаем при каждом платеже. Антон обновит схему и к пятнице проверит расчёт на выборке."
          guard plain == legacy || reply.answer == Model.decision || plain == short else { continue }
          m.threads[i].messages[j].answer = plain == short ? Model.concise([Model.decision]) : Model.decision
          m.threads[i].messages[j].citations = Model.decisionSources
        }
      }
      if demo && m.threads[i].topic == 24 {
        m.threads[i].answer = m.threads[i].answer.replacingOccurrences(
          of: "Антон обещал проверить её", with: "Антон обещал проверить расчёт на выборке")
      }
    }
    m.docs = docs.map { doc in
      var copy = doc
      if copy.revision == nil { copy.revision = UUID() }
      return copy
    }
    m.letters = letters
    m.history = [threads.indices.contains(current) ? current : 0]
    if !demo || work.isEmpty {
      m.right = false
      m.tabs = [.tasks]
      m.pane = .tasks
    }
    return m
  }
}
struct Snapshot: Codable {
  var archived: [ProjectData]?
  var startPage: Bool?
  var pendingDeletion: UUID?
  var retiredKeys: [ConstanceCredential]?
  var projects: [ProjectData], active: Int
  var appearance: String?
  var showTasks: Bool?
  var searchScope: String?
  var replyLength: String?
  var notifications: InboxSettings?
}
@MainActor @Observable final class Library {
  @ObservationIgnored var membershipRevision = UUID()
  var projects = [Model]() { didSet { membershipRevision = UUID() } }
  var archived = [Model]()
  let catalog: WorkspaceCatalog?
  let knowledge: WorkspaceKnowledge?
  var documentIndex = [UUID: [WorkspaceDocument]]()
  var catalogRows: [WorkspaceProject] = []
  var busy = false
  var catalogReady = false
  var pendingDeletion: UUID?
  var retiredKeys = [ConstanceCredential]()
  @ObservationIgnored var lastKeyCleanup: Date?
  var isStartPage = false
  var active = 0 {
    didSet {
      if oldValue != active, projects.indices.contains(oldValue) { projects[oldValue].stopInactiveAgents(leaving: true) }
    }
  }
  var m: Model { projects[active] }
  var editing: Model?
  var creating = false { didSet { if !creating { editing = nil } } }
  func remove(_ p: Model) {
    guard let index = projects.firstIndex(where: { $0 === p }) else { return }
    let before = m
    for item in projects {
      if item.scope == "Все проекты" { item.scope = "Весь проект" }
      for thread in item.threads {
        for exchange in thread.messages where exchange.status?.pending == true && exchange.responseScope == "Все проекты" {
          item.stopReply(exchange.id)
        }
      }
    }
    p.syncGeneration = UUID()
    p.stopAllReplies()
    p.cancelFolderRefresh()
    p.save = nil
    if projects.count == 1 {
      let fresh = Model.empty(name: catalog == nil ? "Без проекта" : "Личное")
      isStartPage = catalog != nil
      wire(fresh)
      projects = [fresh]
    } else {
      if active >= index && active > 0 { active -= 1 }
      projects.remove(at: index)
      active = projects.firstIndex(where: { $0 === before }) ?? active
    }
    if before !== m { inheritPreferences(from: before) }
    schedule()
  }
  var recordingActivity = [WorkspaceRecordingUpdate]()
  var inboxTime = Date()
  var inboxFeedback: String?
  var inboxFocus: InboxID?
  var inboxSettings = InboxSettings() { didSet { schedule() } }
  var today = TaskDeadline.calendar.startOfDay(for: Date())
  func updateDay(_ now: Date = Date()) {
    let current = TaskDeadline.calendar.startOfDay(for: now)
    if today != current { today = current }
  }
  var saveError = ""
  var pending: Task<Void, Never>?
  var blocked = false
  private(set) var externalChange = false
  private(set) var exportName: String?
  private(set) var needsRecovery = false
  @ObservationIgnored private var revision: WorkspaceFile.Revision?
  @ObservationIgnored private var writeLease: WorkspaceFile.Lease?
  @ObservationIgnored private var checkpoint: SHA256Digest?
  @ObservationIgnored private var exported: SHA256Digest?
  var url: URL?
  var quick: QuickController?
  weak var window: NSWindow?
  init(location: URL? = nil, catalog: WorkspaceCatalog? = nil, knowledge: WorkspaceKnowledge? = nil) {
    self.knowledge = knowledge
    self.catalog = catalog
    // A missing location means memory-only. Only the application entry
    // point opts into the user's workspace. Tools, previews, unit tests
    // and isolated sessions cannot inherit that choice implicitly.
    url = location
    #if UITEST
      if url == nil, ProcessInfo.processInfo.environment["FOCUS_ROUNDTRIP"] != nil {
        url = FileManager.default.temporaryDirectory.appending(
          path: "FocusUI-" + TestSession.runID.uuidString
        ).appending(path: "Workspace.json")
      }
    #endif
    var freezeDeadlines = false
    var input = url
    #if !UITEST && !GALLERY
      if let url, url.standardizedFileURL == WorkspaceStorage.defaultFile.standardizedFileURL,
         !FileManager.default.fileExists(atPath: url.path) {
        input = WorkspaceStorage.previousFiles(nextTo: url).first { FileManager.default.fileExists(atPath: $0.path) }
      }
    #endif
    if let url = input, FileManager.default.fileExists(atPath: url.path) {
      do {
        let (data, readVersion) = try WorkspaceFile.read(at: url)
        let snap = try JSONDecoder().decode(Snapshot.self, from: data)
        if url == self.url { revision = readVersion }
        let all = snap.projects + (snap.archived ?? [])
        guard snap.projects.indices.contains(snap.active), Set(all.map(\.uid)).count == all.count,
          all.allSatisfy({
            !$0.threads.isEmpty && Set($0.work.map(\.id)).count == $0.work.count
          })
        else { throw CocoaError(.fileReadCorruptFile) }
        freezeDeadlines = all.contains { project in
          project.work.contains { TaskDeadline.shortcuts.dropLast().contains($0.due) }
        }
        projects = snap.projects.map { $0.restore() }
        archived = (snap.archived ?? []).map { $0.restore() }
        active = snap.active
        isStartPage = snap.startPage == true && m.isPristine
        pendingDeletion = snap.pendingDeletion
        retiredKeys = snap.retiredKeys ?? []
        if let saved = snap.notifications { inboxSettings = saved }
        if let appearance = snap.appearance, ["Системная", "Светлая", "Тёмная"].contains(appearance) { m.appearance = appearance }
        m.showTasks = snap.showTasks ?? true
        if let scope = snap.searchScope, ["Весь проект", "Только задачи"].contains(scope) { m.scope = scope }
        if let length = snap.replyLength { m.length = length == "Кратко" ? length : "Обычно" }
      } catch {
        blocked = true
        saveError =
          "Не удалось открыть Workspace.json. Сохранение отключено, исходный файл оставлен без изменений."
      }
    }
    if projects.isEmpty {
      isStartPage = catalog != nil
      projects = [isStartPage ? Model.empty(name: "Личное") : Model()]
    }
    #if UITEST
      if ProcessInfo.processInfo.environment["FOCUS_MARKDOWN"] == "1" && projects.count == 1
        && m.demo
      {
        let i = m.threads.count
        var sample = Conversation(id: i, title: "Проверка Markdown", question: "", answer: "")
        sample.messages = [.init(question: "Покажи пример расчёта", answer: Gallery.sampleMarkdown)]
        m.threads.append(sample)
      }
    #endif
    for item in projects { wire(item) }
    // Compare logical content, including the in-memory order of decoded sets,
    // rather than byte order in a JSON file from an older app.
    if !freezeDeadlines, revision != nil || blocked, let initial = try? snapshotBytes() {
      checkpoint = SHA256.hash(data: initial)
    }
    if freezeDeadlines { schedule() }
  }
  func wire(_ item: Model) {
    item.host = self
    item.knowledge = knowledge
    item.availableDocuments = item.linked ? documentIndex[item.uid] ?? [] : []
    item.save = { [weak self] in self?.schedule() }
    item.prepareMaterials = { [weak self, weak item] target in
      guard let self, let item, !item.linked, !item.demo, self.catalog != nil, !self.blocked else { return false }
      Task { await self.connectIfNeeded(item, destination: target) }
      return true
    }
  }
  func schedule() {
    if blocked {
      needsRecovery = true
      exportName = nil
      return
    }
    guard url != nil else { return }
    pending?.cancel()
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
      self?.persist()
    }
  }
  private func snapshotBytes(recovery: Bool = false) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(
      Snapshot(archived: archived.map(ProjectData.init), startPage: isStartPage,
               pendingDeletion: recovery ? nil : pendingDeletion,
               retiredKeys: recovery || retiredKeys.isEmpty ? nil : retiredKeys, projects: projects.map(ProjectData.init),
               active: active, appearance: m.appearance, showTasks: m.showTasks,
               searchScope: m.defaultScope, replyLength: m.length, notifications: inboxSettings))
  }

  private func markConflict() {
    blocked = true
    externalChange = true
    needsRecovery = true
    pending?.cancel()
    saveError = "Файл чатов и задач изменился за пределами этого окна. Сохрани копию правок перед закрытием. Версия на диске осталась без изменений."
  }

  /// The lease must be acquired before consuming a crash-recovery marker.
  /// A live deletion in a second process is NOT an interrupted deletion.
  func reserveCatalogWrite() -> Bool {
    guard !blocked, writeLease == nil else { return false }
    guard let url else { return true }
    do {
      let lease = try WorkspaceFile.Lease(url)
      try WorkspaceFile.check(url, expected: revision)
      writeLease = lease
      return true
    } catch WorkspaceFile.Conflict.changed {
      markConflict()
    } catch {
      saveError = "Не удалось сохранить проект на этом Mac. Проверь доступ к папке приложения."
    }
    return false
  }
  func releaseCatalogWrite() { writeLease = nil }

  @discardableResult func persist() -> Bool {
    guard !blocked else { return false }
    guard let url else { return true }
    do {
      pruneInbox()
      let data = try snapshotBytes()
      let stamp = SHA256.hash(data: data)
      if revision != nil && stamp == checkpoint {
        try WorkspaceFile.check(url, expected: revision)
      } else {
        revision = try WorkspaceFile.commit(data, to: url, replacing: revision, lease: writeLease)
        checkpoint = stamp
      }
      saveError = ""
      needsRecovery = false
      return true
    } catch WorkspaceFile.Conflict.changed {
      markConflict()
    } catch {
      saveError = "Не удалось сохранить проект на этом Mac. \(error.localizedDescription)"
    }
    return false
  }

  var hasCurrentFile: Bool {
    guard !blocked else { return false }
    guard let url else { return true }
    do { try WorkspaceFile.check(url, expected: revision); return true }
    catch { return false }
  }

  /// Cmd-W and Cmd-Q can arrive before the deferred write. Re-evaluate the
  /// actual data even if there was an earlier successful manual export.
  func safeToRelease() -> Bool {
    pending?.cancel()
    pending = nil
    guard !busy else { return false }
    guard url != nil else { return true }
    if let bytes = try? snapshotBytes() {
      let digest = SHA256.hash(data: bytes)
      if digest == checkpoint || (pendingDeletion == nil && digest == exported) { return true }
    }
    if persist() { return true }
    needsRecovery = true
    return false
  }

  /// Never let a recovery copy overwrite any existing file.
  func exportUnsaved(to output: URL) throws {
    guard blocked || needsRecovery, output.standardizedFileURL != url?.standardizedFileURL else {
      throw CocoaError(.fileWriteFileExists)
    }
    let data = try snapshotBytes(recovery: true)
    try WorkspaceFile.export(data, to: output)
    exported = SHA256.hash(data: data)
    exportName = output.lastPathComponent
    needsRecovery = false
  }

  private func inheritPreferences(from old: Model, preservingScope: Bool = false) {
    m.appearance = old.appearance
    m.showTasks = old.showTasks
    if !preservingScope { m.scope = old.defaultScope }
    m.length = old.length
    m.side = old.side
  }
  func startProjectBrief(in project: Model) {
    guard let index = projects.firstIndex(where: { $0 === project }) else { return }
    move(index, preservingScope: true)
    project.startProjectBrief()
  }

  func move(_ index: Int, preservingScope: Bool = false) {
    guard projects.indices.contains(index) else { return }
    let old = m
    old.runReturn = nil
    old.material = nil
    old.settings = false
    old.search = false
    active = index
    m.material = nil
    if m !== old { inheritPreferences(from: old, preservingScope: preservingScope) }
    m.expanded = false
    m.inbox = false
    m.project = true
    schedule()
  }
  func create(_ title: String, _ note: String, id: UUID = UUID()) {
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, !conflict(clean, except: editing, creating: id) else { return }
    if let editing {
      editing.name = clean
      isStartPage = false
      editing.about = note
      creating = false
      schedule()
      return
    }
    let p = Model.empty(name: clean, id: id)
    p.about = note
    p.focusPrompt = 1
    isStartPage = false
    wire(p)
    projects.append(p)
    creating = false
    move(projects.count - 1)
    persist()
  }
  func present() {
    if let window, window.isVisible {
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
    } else { WorkspaceAction.show() }
  }
}
