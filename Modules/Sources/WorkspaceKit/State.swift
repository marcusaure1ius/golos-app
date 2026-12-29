import AppKit
import SwiftUI

enum Detail: String, Codable, CaseIterable, Identifiable {
  case task = "Задача"
  case meeting = "Встреча"
  case doc = "Документ"
  case files = "Источники"
  case file = "Файл"
  case tasks = "Все задачи"
  var id: Self { self }
  var icon: String {
    switch self {
    case .task: "checkmark.circle"
    case .meeting: "waveform"
    case .doc, .file: "doc.text"
    case .files: "books.vertical"
    case .tasks: "list.bullet.indent"
    }
  }
  var title: String {
    switch self {
    case .task: "Карточка задачи"
    case .meeting: "Архитектура модели платежей"
    case .doc: "Схема обработки платежа"
    case .files: "Источники проекта"
    case .file: "Файл проекта"
    case .tasks: "Задачи проекта"
    }
  }
}
enum Stage: String, Codable, CaseIterable {
  case planned = "В планах"
  case doing = "В работе"
  case done = "Готово"
  var icon: String {
    switch self {
    case .planned: "circle"
    case .doing: "circle.lefthalf.filled"
    case .done: "checkmark.circle.fill"
    }
  }
  var color: Color {
    switch self {
    case .planned: .secondary
    case .doing: .orange
    case .done: .green
    }
  }
}
struct Work: Identifiable, Codable, Equatable {
  var id: Int
  var name: String
  var stage: Stage = .planned
  var who: String = "Я"
  var due: String = "Без срока"
  var note: String = ""
  var parts: [Part] = []
  var links: [Attachment]?
  var origin: UUID?
  var agentSignature: String?
  var provenance: [Attachment]?
  var completed: Int { parts.filter(\.done).count }
  var prefix = "ML"
  var code: String { "\(prefix)-\(id)" }
  struct Part: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var done = false
  }
}
struct Conversation: Identifiable, Codable {
  var id: Int
  var title: String
  var question: String
  var answer: String
  var messages: [Exchange] = []
  var draft = ""
  var attachments: [Attachment] = [] {
    didSet {
      if case .insight = alertID {
        let retained = Set(attachments.map(\.identity))
        let required = insightSources ?? oldValue.map(\.identity)
        if required.isEmpty || !required.allSatisfy(retained.contains) { alertText = nil }
      } else if let alertID, !attachments.contains(where: alertID.matches) { alertText = nil }
      // Attaching a one-off file from Finder also runs through this observer.
      // Removing it later must not silently bring back a cloud selection.
      if replyMode == .direct && !attachments.isEmpty ||
          replyMode == .sources && attachments.contains(where: { !$0.isLibrarySource }) {
        replyMode = .local
      }
    }
  }
  var pinned = false
  var topic: Int?
  var alertText: String? { didSet { if alertText == nil { alertID = nil } } }
  // The notification depends only on its original sources. Extra files in
  // the draft can be added and removed independently, including after relaunch.
  private(set) var insightSources: [Attachment.Identity]?
  var alertID: InboxID? {
    didSet {
      if case .insight = alertID { insightSources = attachments.map(\.identity) }
      else { insightSources = nil }
    }
  }
  var replyMode: ReplyMode?
  var token: UUID? = UUID()
  struct Exchange: Identifiable, Codable {
    var id = UUID()
    let question: String
    var answer: String
    var files: [Attachment] = []
    var citations: [Attachment] = []
    var notice: String?
    var alertID: InboxID?
    var status: ReplyStatus?
    var detail: String?
    var proposedTitle: String?
    var proposedTask: TaskDraft?
    var reviewTaskTitle: String?
    var hasExcerptMarkup: Bool?
    var memoryProjectID: UUID?
    var selectedSources: [Attachment]?
    var responseScope: String?
    var provider: String?
    var requiresConnectionSettings: Bool?
    var mode: ReplyMode?
    var agentTools: [AgentTool]?
    var agentSavedTasks: [Int]?
    var agentReviewPending: Bool?
    var createdAt: Date? = Date()
  }
}

@MainActor @Observable final class Model {
  var uid = UUID()
  var high = 0
  var removal: Removal?
  var dateEditor: TaskTarget?
  var assigneeEditor: TaskTarget?
  var focusedAnswer: UUID?
  var meetingForm = false
  var memoryNote: MemoryNoteDraft?
  var listing = false
  var moment = "32:14"
  var viewedMeeting: UUID?
  var viewedRecording: String?
  private(set) var recordingVisit = UUID()
  var segmentKey: String?
  var segmentDigest: String?
  var recordingSource = WorkspaceRecordings()
  var scopeMeeting: UUID?
  var meetings: [Minutes] = [] { didSet { save?() } }
  var folders: [LinkFolder] = [] { didSet { save?() } }
  @ObservationIgnored var scanID = UUID()
  @ObservationIgnored var folderJob: Task<FolderScan, Never>?
  var scanning = false
  var taskDraft = TaskDraft() { didSet { save?() } }
  init() { for i in 0..<4 { threads[i].topic = [24, 25, 26, 23][i] } }

  var name = "ML-модели"
  var about = ""
  var demo = true
  var inbox = false { didSet { if inbox { runReturn = nil } } }
  var letters = Notice.samples { didSet { save?() } }
  var docs: [LocalDoc] = [] { didSet { save?() } }
  var preview: LocalDoc?
  var previewLink: Attachment?
  var knowledge: WorkspaceKnowledge?
  // A preview is valid only for the configuration it was made against.
  // Removing a rule must not restore the consent that preceded its creation.
  private(set) var automationRevision = UUID()
  var automation = AutomationBook() {
    didSet {
      if oldValue.rules.map(\.version) != automation.rules.map(\.version) { automationRevision = UUID() }
      save?()
    }
  }
  var runningAutomation = false
  var automationError: InsightProblem?
  struct RunReturn {
    let run: UUID
    let inbox: UUID?
  }
  var runReturn: RunReturn?
  var runOrigin: UUID?
  var selectedRun: UUID? { didSet { if selectedRun != oldValue { runOrigin = nil } } }
  var insights: InsightScan?
  var scanningInsights = false
  var validatingNotice = false
  var insightError: InsightProblem?
  var nextInsightScan: Date?
  var constance: ConstanceReplica? { didSet { save?() } }
  var priorBoards: [ConstanceReplica] = [] { didSet { save?() } }
  var synchronizing = false
  var lastBoardAttempt: Date?
  var syncMessage: String?
  var syncError: String?
  var showSync = false
  @ObservationIgnored var syncGeneration = UUID()
  var availableDocuments: [WorkspaceDocument] = []
  var readingDocument: Attachment?
  var documentVisit = UUID()
  var importing = false
  var warning = ""
  var save: (() -> Void)?
  var rename: Int?
  var newName = ""
  @ObservationIgnored weak var host: Library?
  var agentProgress: [UUID: AgentProgress] = [:]
  var agentReviews: [UUID: AgentReview] = [:]
  var previews: [UUID: WorkspaceGeneration.Preview] = [:]
  @ObservationIgnored var answerTasks = [UUID: Task<Void, Never>]()
  var responding: UUID? {
    guard threads.indices.contains(current), let last = threads[current].messages.last, last.status?.pending == true else { return nil }
    return last.id
  }
  var work = [
    Work(
      id: 24, name: "Обновить схему расчёта признаков", stage: .doing, who: "Антон Морозов",
      due: TaskDeadline.freeze("В пятницу"),
      note:
        "В схеме второй версии заменить ночную выгрузку на расчёт в момент платежа. Сохранить проверку лимитов и порядок остальных шагов.",
      parts: [
        .init(name: "Сверить решение с записью встречи", done: true),
        .init(name: "Обновить блок расчёта в схеме"),
        .init(name: "Проверить расчёт на тестовой выборке"),
      ]),
    Work(
      id: 25, name: "Уточнить окно наблюдения", stage: .planned, who: "Я", due: TaskDeadline.freeze("Завтра"),
      note: "Уточнить, за какой период собирать операции для расчёта частоты платежей."),
    Work(
      id: 26, name: "Проверить качество разметки", stage: .doing, who: "Антон Морозов",
      note: "Проверить спорные случаи на контрольной выборке."),
    Work(
      id: 23, name: "Согласовать метрику качества", stage: .done, who: "Мария Орлова",
      note: "Основная метрика пилота — доля найденных ошибок при заданной точности."),
  ] { didSet { save?() } }
  var threads = [
    Conversation(
      id: 0, title: "Модель по платежам",
      question: "Что решили по модели платежей? Покажи, что теперь нужно поменять в схеме.",
      answer:
        "На встрече договорились считать признаки **в момент платежа**. Сейчас по схеме данные загружаются ночью, и модель видит операции только на следующий день.\n\n### Что изменить в схеме\n\n1. Убрать ночную выгрузку из цепочки расчёта.\n2. Поставить расчёт признаков после проверки лимитов, до оценки риска.\n3. Сверить результат с тестовой выборкой. Антон обещал проверить расчёт на выборке к пятнице.\n\n**Открытый вопрос.** За сколько дней учитывать историю платежей? На встрече вы это не решили."
    ),
    Conversation(
      id: 1, title: "Окно наблюдения", question: "О чём договорились по окну наблюдения?",
      answer:
        "Период пока открыт. Тебе нужно уточнить, сколько дней истории учитывать при расчёте частоты платежей. Я нашёл это в задаче ML-25."
    ),
    Conversation(
      id: 2, title: "Выборка для проверки", question: "Кто проверит выборку?",
      answer:
        "Антон проверит расчёт на тестовой выборке к пятнице. Отдельно он проверяет разметку спорных операций."
    ),
    Conversation(
      id: 3, title: "Метрики пилота", question: "Как будем оценивать пилот?",
      answer:
        "Мария предложила измерять долю найденных ошибок при заданной точности. Команда согласовала метрику."
    ),
  ] { didSet { save?() } }
  var history = [0] {
    didSet { if oldValue.last != history.last { stopInactiveAgents() } }
  }
  var future: [Int] = []
  var current: Int { history.last ?? 0 }
  var selected = 0
  var tabs: [Detail] = [.task, .meeting]
  var pane = Detail.task
  var right = true
  var expanded = false
  var side = true
  var compact = false
  var search = false
  var preference: PreferencePage = .general
  var settings = false {
    didSet {
      if settings { runReturn = nil }
      else if runOrigin != nil { selectedRun = nil }
    }
  }
  var materialNavigation = WorkspaceNavigation()
  var materialRevision = 0
  var wasLinked = false
  var localName: String?
  var prepareMaterials: ((WorkspaceDestination) -> Bool)?
  var linked = false
  var material: WorkspaceDestination?
  var project = true
  var board = false
  var showTasks = true { didSet { save?() } }
  private(set) var defaultScope = "Весь проект"
  var scope = "Весь проект" {
    didSet {
      if threads.indices.contains(current), threads[current].replyMode == .sources,
         draftIssue(for: .sources) != nil {
        threads[current].replyMode = .local
      }
      if scope != "Только встреча" {
        if scope != "Все проекты" { defaultScope = scope }
        scopeMeeting = nil
      }
      save?()
    }
  }
  var hasAnswerScope: Bool {
    if replyMode == .direct || !threads[current].attachments.isEmpty || scope != "Только встреча" { return true }
    guard let scopeMeeting else { return demo }
    return meetings.contains { $0.id == scopeMeeting }
  }
  var length = "Обычно" { didSet { save?() } }
  var appearance = "Системная" { didSet { save?() } }
  var quickDraft = "" { didSet { save?() } }
  var focusPrompt = 0
  var adding = false { didSet { save?() } }
  var draftPart = ""
  var addingPart = false
  var preferred: ColorScheme? {
    appearance == "Системная" ? nil : (appearance == "Тёмная" ? .dark : .light)
  }
  var task: Work { work[selected] }
  func sidebar() {
    if compact, right {
      side = true
      expanded = false
      right = false
      return
    }
    if expanded {
      expanded = false
      side = true
    } else {
      side.toggle()
    }
  }
  func open(_ page: Detail) {
    runReturn = nil
    if page == .files && prepareMaterials?(.projectSources(uid)) == true { return }
    if linked && page == .files {
      browse(.projectSources(uid))
      return
    }
    material = nil
    if page == .task && work.isEmpty {
      open(.tasks)
      return
    }
    if !tabs.contains(page) { tabs.append(page) }
    pane = page
    right = true
    search = false
  }
  func close(_ page: Detail) {
    if pane == page { runReturn = nil }
    tabs.removeAll { $0 == page }
    if tabs.isEmpty {
      right = false
      expanded = false
    } else if pane == page {
      pane = tabs[0]
    }
  }
  func toggleRight() {
    expanded = false
    if right { runReturn = nil; right = false } else { open(pane) }
  }
  func cancelPart() {
    draftPart = ""
    addingPart = false
  }
  func cancelTask() {
    taskDraft = TaskDraft()
    adding = false
  }
  func cancelEditor() -> Bool {
    guard right, !search, !settings else { return false }
    if pane == .task && addingPart {
      cancelPart()
      return true
    }
    if pane == .tasks && adding {
      cancelTask()
      return true
    }
    return false
  }
  func moveTask(_ id: Int, to stage: Stage?) {
    guard let stage, let i = work.firstIndex(where: { $0.id == id }), work[i].stage != stage else {
      return
    }
    work[i].stage = stage
  }
  func select(_ i: Int) {
    guard work.indices.contains(i) else { return }
    selected = i
    cancelPart()
    open(.task)
  }
  func addPart() {
    let text = draftPart.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    work[selected].parts.append(.init(name: text))
    draftPart = ""
    addingPart = false
  }
  func create() {
    let text = draftTask.clean
    guard !text.isEmpty else { return }
    if let item = taskFrom(taskDraft.origin) {
      cancelTask()
      view(Attachment(item))
      return
    }
    let last = max(high, work.map(\.id).max() ?? 0)
    guard last < Int.max else { warning = "Не удалось выдать новый номер задачи."; return }
    high = last + 1
    work.append(Work(id: high, name: text, who: taskDraft.assignee, due: TaskDeadline.freeze(taskDraft.due),
                     note: fromAnswer.clean, links: links, origin: taskDraft.origin, provenance: taskDraft.provenance, prefix: demo ? "ML" : "T"))
    cancelTask()
    select(work.count - 1)
  }
  func newTask() {
    settings = false
    open(.tasks)
    adding = true
  }
  func show(_ i: Int) {
    runReturn = nil
    focusedAnswer = nil
    material = nil
    search = false
    settings = false
    inbox = false
    project = true
    expanded = false
    if current != i {
      history.append(i)
      future = []
    }
    syncTopic()
  }
  func syncTopic() {
    if right, let i = work.firstIndex(where: { $0.id == threads[current].topic }) { select(i) }
  }
  func closePreferences() {
    if preference == .automations, runOrigin != nil, selectedRun != nil, let host, host.m === self {
      host.returnFromInboxRun(self)
    } else { settings = false }
  }

  func returnToRun() {
    guard let target = runReturn else { return }
    runReturn = nil
    guard automation.run(target.run) != nil else {
      warning = "Этого запуска больше нет в журнале."
      return
    }
    selectedRun = target.run
    runOrigin = target.inbox
    browse(.preferences(.automations))
  }

  func back() {
    if settings { closePreferences(); return }
    if runReturn != nil { returnToRun(); return }
    if material != nil { material = nil; return }
    if inbox {
      inbox = false
      return
    }
    if history.count > 1 {
      future.append(history.removeLast())
      syncTopic()
    }
  }
  func forward() {
    if let next = future.popLast() {
      runReturn = nil
      history.append(next)
      syncTopic()
    }
  }
  func newChat() {
    if let i = threads.firstIndex(where: {
      !$0.pinned && ["Новый чат", "Новый диалог"].contains($0.title) && $0.question.isEmpty
        && $0.messages.isEmpty && $0.draft.isEmpty && $0.attachments.isEmpty && $0.alertText == nil
    }) {
      show(i)
    } else {
      let i = threads.count
      threads.append(.init(id: i, title: "Новый чат", question: "", answer: ""))
      show(i)
    }
    focusPrompt += 1
  }
  func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }
  func attach(_ a: Attachment) {
    if let i = threads[current].attachments.firstIndex(where: { $0.identity == a.identity }) {
      threads[current].attachments[i] = a
    } else { threads[current].attachments.append(a) }
    if threads[current].replyMode == .sources && draftIssue(for: .sources) != nil {
      threads[current].replyMode = .local
    }
    inbox = false
    expanded = false
    focusPrompt += 1
  }
  func view(_ a: Attachment) {
    if let id = a.ownerID, id != uid {
      let destination = a.kind == .task || a.kind == .tasks ? taskOwner(a) : owner(id)
      guard let owner = destination, let host else { warning = "Проект источника больше не доступен."; return }
      host.visit(owner) { owner.view(a) }
      return
    }
    switch a.kind {
    case .task:
      if let idx = work.firstIndex(where: { $0.id == a.taskID }) {
        select(idx)
      } else {
        warning = "Эта задача удалена."
      }
    case .meeting:
      listing = false
      recordingVisit = UUID()
      viewedRecording = a.recordingID
      segmentKey = a.segmentKey
      segmentDigest = a.recordingDigest
      viewedMeeting = a.meetingID
      moment = a.stamp ?? (a.recordingID == nil && a.meetingID == nil ? "32:14" : "")
      open(.meeting)
    case .doc, .tasks, .files: open(a.kind)
    case .file:
      if a.fromIndex, !docs.contains(where: { a.refers(to: $0) }) {
        warning = "Этот файл изменился или исключён из проекта. Открой актуальную версию в источниках."
        return
      }
      documentVisit = UUID()
      previewLink = a
      readingDocument = a.document == nil ? nil : a
      if a.document != nil {
        preview = nil
        open(.file)
      } else if let d = docs.first(where: { $0.url == a.url }) {
        preview = d
        open(.file)
      } else if let url = a.url {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      }
    }
  }
  static func concise(_ blocks: [String]) -> String {
    let plain = blocks.map { block in
      block.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "### ", with: "")
        .replacingOccurrences(of: "> ", with: "").replacingOccurrences(of: "\n", with: " ")
    }
    return plain.map { text in
      if text == decision.replacingOccurrences(of:"**",with:"") {
        return "Признаки считаем при каждом платеже. Антон обновит схему и к пятнице проверит расчёт на выборке. Окно наблюдения не определено."
      }
      if text.contains("|---") { return "Схема описывает ночной расчёт. Команда выбрала расчёт после проверки лимитов при каждом платеже." }
      if text.count <= 160 { return text }
      if let stop = text.firstIndex(where: { "!?".contains($0) }) { return String(text[...stop]) }
      if let end = text.range(of: ". ") { return String(text[..<end.upperBound]).trimmingCharacters(in: .whitespaces) }
      return text
    }.joined(separator: "\n\n")
  }
}
