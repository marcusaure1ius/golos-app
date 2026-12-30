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
  case linkedTasksForLatestMeeting(Status)

  var taskStep: AgentStep {
    switch self {
    case .linkedTasksForLatestMeeting(.all): .init(.listTasks, "all")
    case .linkedTasksForLatestMeeting(.open): .init(.listTasks, "open")
    case .linkedTasksForLatestMeeting(.completed): .init(.listTasks, "done")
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
      задачи?(?:,?\sкоторые)?\s(?:связаны\sс\sпоследней\sвстречей|привязаны\sк\sпоследней\sвстрече|
      по\sпоследней\sвстрече|с\sпоследней\sвстречи)
      (?:\s(?:(?:еще|уже)\s)?(открыты|(?:не\s)?(?:закрыты|завершены|выполнены|
      закрыли|завершили|выполнили|(?:успели|удалось)\s(?:закрыть|завершить|выполнить))))?$
      /#
    guard let match = question.wholeMatch(of: pattern) else { return nil }
    let before = match.1
    let after = match.2
    guard before == nil || after == nil else { return nil }
    guard let filter = before ?? after, filter != "все", filter != "всех" else {
      return .linkedTasksForLatestMeeting(.all)
    }
    let open = filter.hasPrefix("не") || filter.hasPrefix("открыт")
    return .linkedTasksForLatestMeeting(open ? .open : .completed)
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

  private mutating func perform<T>(_ tool: AgentTool, read: (Model) -> T) throws -> T {
    try Task.checkCancellation()
    guard model.uid == project else { throw Failure.scope }
    guard remaining > 0 else { throw Failure.stepLimit }
    remaining -= 1
    trace.append(tool)
    let value = read(model)
    try Task.checkCancellation()
    guard model.uid == project else { throw Failure.scope }
    return value
  }

  mutating func run(_ plan: AgentPlan, turn: Turn) throws -> LocalAnswer {
    guard turn.scope == "Весь проект", turn.files.isEmpty, !turn.selected else {
      throw Failure.scope
    }
    switch plan {
    case .linkedTasksForLatestMeeting(let status):
      let (meetings, availability) = try perform(.listMeetings) { model in
        let available = model.meetings.map { ($0.date, Attachment($0)) } +
          model.recordingSource.list(model.uid).map { ($0.date, Attachment($0)) }
        return (available, model.recordingSource.availability(model.uid))
      }
      guard case .scanned(let unavailable) = availability else {
        return LocalAnswer(text: "Список встреч ещё загружается. Повтори вопрос чуть позже.")
      }
      let newest = meetings.map(\.0).max()
      if let unavailable, unavailable >= (newest ?? .distantPast) {
        return LocalAnswer(text: "Последняя запись пока недоступна для чата. Проверь её в разделе «Встречи».")
      }
      guard let latest = newest else {
        return LocalAnswer(text: "В проекте пока нет встреч.")
      }
      let candidates = meetings.filter { $0.0 == latest }
      guard candidates.count == 1, let meeting = candidates.first?.1 else {
        return LocalAnswer(text: "Несколько встреч начались одновременно. Уточни нужную встречу в разделе «Встречи».")
      }
      let owner = project
      let tasks = try perform(.listTasks) { model in
        model.work.filter { task in
          if status == .open && task.stage == .done { return false }
          if status == .completed && task.stage != .done { return false }
          return task.linked(to: meeting, project: owner)
        }
      }
      let label: String, heading: String
      switch status {
      case .open: (label, heading) = ("открытых задач", "Открытые задачи")
      case .completed: (label, heading) = ("завершённых задач", "Завершённые задачи")
      case .all: (label, heading) = ("задач", "Задачи")
      }
      guard !tasks.isEmpty else {
        return LocalAnswer(text: "К встрече «\(meeting.name)» не привязано \(label).", sources: [meeting])
      }
      let rows = tasks.map { "- **\($0.code)** \($0.name) · \($0.stage.rawValue)" }
      let title = "\(heading) со ссылкой на встречу «\(meeting.name)» (\(rows.count))"
      return LocalAnswer(text: title + "\n\n" + rows.joined(separator: "\n"),
                         sources: [meeting] + tasks.map(Attachment.init))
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
