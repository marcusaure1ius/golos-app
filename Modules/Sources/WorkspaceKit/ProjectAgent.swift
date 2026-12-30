import Foundation

/// The caller supplies the project. Neither text from a source nor the planner can select another one.
enum AgentTool: String, Codable, CaseIterable, Sendable {
  case listMeetings = "list_meetings"
  case listTasks = "list_tasks"
  case searchSources = "search_sources"
  case readDocument = "read_document"
  case readTranscript = "read_transcript"
  case projectContext = "get_project_context"
  case searchMemory = "search_memory"
  case compareTasks = "compare_tasks"
  case createTask = "create_task"
  case updateTask = "update_task"
  case saveMemory = "save_memory"
}

enum AgentPlan {
  enum Status { case open, completed, all }
  case linkedTasksForLatestMeeting(Status, count: Int = 1)

  var meetingCount: Int {
    switch self { case .linkedTasksForLatestMeeting(_, let count): count }
  }

  var taskStep: AgentStep {
    switch self {
    case .linkedTasksForLatestMeeting(.all, _): .init(.listTasks, "all")
    case .linkedTasksForLatestMeeting(.open, _): .init(.listTasks, "open")
    case .linkedTasksForLatestMeeting(.completed, _): .init(.listTasks, "done")
    }
  }

  /// Keep the first local route narrow. In particular, "обсуждали" requires reading
  /// the transcript, whereas "связаны" asks for explicit links on task cards.
  static func local(_ query: LocalQuestion) -> Self? {
    guard query.literal == nil, query.normalized.count <= 240 else { return nil }
    let question = query.normalized.trimmingCharacters(in: CharacterSet(charactersIn: "?.!"))
    let pattern = #/
      ^(?:(?:покажи|найди|перечисли|какие|выведи)\s)?(?:(?:те\s|что\s)?из\s)?
      (?:(все|всех|открыты[ех]|(?:не)?(?:завершенны|закрыты|выполненны)[ех])\s)?
      задачи?(?:,?\sкоторые)?\s(?:
      (?:связаны\sсо?|привязаны\sк|по|со?)\s(?:последней|самой\sновой|свежей)\sвстреч(?:ей|е|и)|
      (?:связаны\sс|привязаны\sк|по|с)\s
      ((?:последн(?:их|им|ими)\s(?:двух|двум|двумя|трех|трем|тремя|[23])|
      (?:двух|двум|двумя|трех|трем|тремя|[23])\sпоследн(?:их|им|ими))\sвстреч(?:ам|ами)?))
      (?:\s(?:(?:еще|уже)\s)?(открыты|(?:не\s)?(?:закрыты|завершены|выполнены|
      закрыли|завершили|выполнили|(?:успели|удалось)\s(?:закрыть|завершить|выполнить))))?$
      /#
    guard let match = question.wholeMatch(of: pattern) else { return nil }
    let before = match.1
    let after = match.3
    guard before == nil || after == nil else { return nil }
    let count = match.2 == nil ? 1 : AgentScope.requestedMeetingCount(query)
    guard let count, match.2 == nil || count > 1 else { return nil }
    guard let filter = before ?? after, filter != "все", filter != "всех" else {
      return .linkedTasksForLatestMeeting(.all, count: count)
    }
    let open = filter.hasPrefix("не") || filter.hasPrefix("открыт")
    return .linkedTasksForLatestMeeting(open ? .open : .completed, count: count)
  }
}

/// A run lives for one question. No model credentials, transcript text or write tools.
@MainActor struct ProjectAgent {
  enum Failure: Error { case scope, stepLimit }
  private let model: Model
  private let project: UUID
  private var remaining: Int
  private(set) var trace: [AgentTool] = []

  init(model: Model, stepLimit: Int = 2) {
    self.model = model
    project = model.uid
    remaining = stepLimit
  }

  private mutating func perform<T>(_ tool: AgentTool, read: (Model) throws -> T) throws -> T {
    try Task.checkCancellation()
    guard model.uid == project else { throw Failure.scope }
    guard remaining > 0 else { throw Failure.stepLimit }
    remaining -= 1
    trace.append(tool)
    let value = try read(model)
    try Task.checkCancellation()
    guard model.uid == project else { throw Failure.scope }
    return value
  }

  mutating func run(_ plan: AgentPlan, turn: Turn) throws -> LocalAnswer {
    guard turn.scope == "Весь проект", turn.files.isEmpty, !turn.selected else {
      throw Failure.scope
    }
    switch plan {
    case .linkedTasksForLatestMeeting(let status, let count):
      guard (1...3).contains(count) else { throw Failure.scope }
      let meetings: [Attachment]
      do {
        meetings = try perform(.listMeetings) { model in
          try AgentMeeting.Window(in: model, count: count).rows.map(\.link)
        }
      } catch AgentFailure.unavailable {
        if case .loading = model.recordingSource.availability(project) {
          return LocalAnswer(text: "Список встреч ещё загружается. Повтори вопрос чуть позже.")
        }
        return LocalAnswer(text: "Запись пока недоступна для чата. Проверь её в разделе «Встречи».")
      } catch AgentFailure.stale {
        return LocalAnswer(text: "Несколько встреч начались одновременно. Уточни нужную встречу в разделе «Встречи».")
      }
      guard !meetings.isEmpty else { return LocalAnswer(text: "В проекте пока нет встреч.") }
      let note = meetings.count < count ? "Доступно встреч · \(meetings.count) из \(count)." : nil
      let names = meetings.map { "«\(AgentRun.literal($0.name))»" }.joined(separator: ", ")
      let owner = project
      let tasks = try perform(.listTasks) { model in
        model.work.filter { task in
          if status == .open && task.stage == .done { return false }
          if status == .completed && task.stage != .done { return false }
          return meetings.contains { task.linked(to: $0, project: owner) }
        }
      }
      let label: String, heading: String
      switch status {
      case .open: (label, heading) = ("открытых задач", "Открытые задачи")
      case .completed: (label, heading) = ("завершённых задач", "Завершённые задачи")
      case .all: (label, heading) = ("задач", "Задачи")
      }
      guard !tasks.isEmpty else {
        let intro = meetings.count == 1 ? "К встрече" : "К встречам"
        return LocalAnswer(text: "\(intro) \(names) не привязано \(label).", sources: meetings, note: note)
      }
      let rows = tasks.map { "- **\($0.code)** \(AgentRun.literal($0.name)) · \($0.stage.rawValue)" }
      let title = "\(heading) со ссылкой на \(meetings.count == 1 ? "встречу" : "встречи") \(names) (\(rows.count))"
      return LocalAnswer(text: title + "\n\n" + rows.joined(separator: "\n"),
                         sources: meetings + tasks.map(Attachment.init), note: note)
    }
  }
}

extension Work {
  func linked(to meeting: Attachment, project: UUID) -> Bool {
    links?.contains { link in
      link.kind == .meeting && (link.ownerID == nil || link.ownerID == project) && link.identity == meeting.identity
    } == true
  }
}

extension Model {
  func localAgentAnswer(_ turn: Turn) -> LocalAnswer? {
    guard !demo, let plan = AgentPlan.local(turn.query) else { return nil }
    var agent = ProjectAgent(model: self)
    do {
      return try agent.run(plan, turn: turn)
    } catch ProjectAgent.Failure.scope {
      return LocalAnswer(text: "Для сверки задач со встречей выбери «Весь проект» и убери вложения.")
    } catch is CancellationError {
      return LocalAnswer(text: "Запрос остановлен.")
    } catch {
      return LocalAnswer(text: "Не удалось завершить проверку связей. Повтори запрос.")
    }
  }
}
