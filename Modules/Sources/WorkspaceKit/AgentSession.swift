import Foundation

/// Transient text never enters the saved transcript. The durable log is an
/// allow-listed sequence of tool names, not prompts, arguments or model traces.
struct AgentProgress {
  var label: String
  var tools = [AgentTool]()
  var partial = ""
  var total = 0
  var usage = AgentUsage()
}

enum AgentEvent {
  case planning, receiving, executing(AgentTool, Int), output(String), usage(AgentUsage)

  func apply(to state: inout AgentProgress) {
    switch self {
    case .planning: state.label = "Составляю план"
    case .receiving: state.label = "Проверяю план модели"
    case .executing(let tool, let total):
      state.tools.append(tool)
      state.total = total
      state.label = tool.label
    case .output(let text): state.partial = text
    case .usage(let value): state.usage = value
    }
  }
}

@MainActor final class AgentRun {
  let scope: AgentScope
  let permit: AgentPermit
  let model: Model
  private(set) var started = ContinuousClock.now
  let limit: Duration
  private var cancelled = false
  private let deadline = AgentDeadline<LocalAnswer>()
  private var seen = Set<AgentTool>()
  var turn: Turn { scope.turn }
  var latest: [AgentMeeting] = []
  var recent: AgentMeeting.Window?
  var lines: [AgentLine] = []
  var tasks: [Work] = []
  var changes: [AgentEdit] = []
  var memoryLinks: [Attachment] = []
  var memoryPassages: [Int: String] = [:]
  var references: [Attachment] = []
  var sections: [String] = []
  var notes: [String] = []
  var searchResults: [Attachment] = []
  var searched = false
  var comparing = false
  var truncated = false
  var validatedTasks: [Work]?
  var transcriptPins: [Attachment] = []
  var memoryRevision: String?
  var briefPin: ProjectBrief.Pin?
  var manualTexts: [UUID: String] = [:]
  var eventObserver: ((AgentEvent) -> Void)?

  init(scope: AgentScope, permit: AgentPermit, model: Model, limit: Duration = .seconds(75)) {
    self.scope = scope
    self.permit = permit
    self.model = model
    self.limit = limit
  }

  func cancel() {
    cancelled = true
    deadline.cancel()
  }

  func emit(_ event: AgentEvent) {
    guard !cancelled, !Task.isCancelled, model.responding == turn.id else { return }
    event.apply(to: &model.agentProgress[turn.id, default: AgentProgress(label: "")])
    eventObserver?(event)
  }

  func check() throws {
    guard !cancelled else { throw CancellationError() }
    guard started.duration(to: .now) < limit else { throw AgentFailure.timeout }
    try scope.check(model, links: references + transcriptPins + searchResults)
    try recent?.check(model)
    if let briefPin, !briefPin.matches(model) { throw AgentFailure.stale }
    if let validatedTasks, model.work != validatedTasks { throw AgentFailure.stale }
    for (id, text) in manualTexts where !model.meetings.contains(where: { $0.id == id && $0.text == text }) {
      throw AgentFailure.stale
    }
  }

  func validate() async throws {
    try check()
    try await permit.validate(additional: references + transcriptPins + searchResults)
    if let memoryRevision, let read = model.knowledge?.memory?.currentRevision,
       try await read() != memoryRevision { throw AgentFailure.stale }
    try check()
  }

  func runCloud(approved: Set<UUID>) async throws -> LocalAnswer {
    try permit.consume(approved)
    return try await bounded { [self] in
      try await planAndExecute()
    }
  }

  func execute(_ plan: [AgentStep]) async throws -> LocalAnswer {
    try await bounded { [self] in try await perform(plan) }
  }

  private func bounded(_ operation: @escaping @MainActor () async throws -> LocalAnswer) async throws -> LocalAnswer {
    started = .now
    let result = try await deadline.run(for: limit, operation: operation)
    try check()
    if !changes.isEmpty || !memoryLinks.isEmpty {
      model.agentReviews[turn.id] = AgentReview(run: self)
    }
    return result
  }

  private func planAndExecute() async throws -> LocalAnswer {
    guard let service = permit.service, let modelName = permit.modelName else { throw AgentFailure.restricted }
    try await validate()
    emit(.planning)
    let input = scope.planInput(model: modelName)
    let result = try await service.plan(input, { [self] in try await validate() }, { [self] in emit(.receiving) })
    try await validate()
    let cost = result.usage.costUSD ?? 0
    guard cost.isFinite, cost >= 0, permit.route?.endpoint != .openRouter || cost <= OpenRouterPlanner.reservationUSD
    else { throw AgentFailure.budget }
    emit(.usage(result.usage))
    let steps = try input.decode(result.content)
    return try await perform(steps)
  }

  private func perform(_ plan: [AgentStep]) async throws -> LocalAnswer {
    try scope.planInput(model: "").validate(plan)
    if let count = scope.meetingCount {
      guard plan.last?.tool == .compareTasks, plan.first?.argument == String(count) else {
        throw AgentFailure.invalidPlan
      }
    }
    comparing = plan.last?.tool == .compareTasks
    for step in plan {
      guard seen.insert(step.tool).inserted else { throw AgentFailure.invalidPlan }
      try await validate()
      emit(.executing(step.tool, plan.count))
      await Task.yield()
      try check()
      switch step.tool {
      case .listMeetings: try listMeetings(count: Int(step.argument) ?? 1)
      case .listTasks: try listTasks(status: step.argument)
      case .readTranscript: try await readTranscripts()
      case .readDocument: try await readDocuments()
      case .searchSources: try await searchSources(step.argument)
      case .searchMemory: try await searchMemory(step.argument)
      case .projectContext:
        if turn.query.requestsBrief { try await projectBrief() } else { describeProject() }
      case .compareTasks: try await compare()
      case .createTask: try proposeCreation()
      case .updateTask: try proposeUpdate()
      case .saveMemory: try await proposeNote()
      }
      try await validate()
      if !sections.isEmpty { emit(.output(sections.joined(separator: "\n\n"))) }
    }
    guard !sections.isEmpty else { throw AgentFailure.invalidPlan }
    return LocalAnswer(text: sections.joined(separator: "\n\n"), sources: references,
                       note: notes.isEmpty ? nil : notes.joined(separator: " "),
                       memoryProjectID: (seen.contains(.searchMemory) || (turn.query.requestsBrief && !turn.selected &&
                        turn.scope == "Весь проект" && scope.linked)) ? scope.project : nil)
  }

  func cite(_ link: Attachment) -> Int {
    if let index = references.firstIndex(of: link) { return index + 1 }
    references.append(link)
    return references.count
  }
}

extension Model {
  func needsLocalAgent(_ turn: Turn) -> Bool {
    guard !demo else { return false }
    return (turn.query.requestsBrief && (turn.scope != "Все проекты" || turn.selected)) ||
      AgentScope.comparisonCount(turn.query) != nil || AgentScope.requestsUpdate(turn.query) ||
      AgentScope.requestsNote(turn.query) || (!turn.selected && turn.query.comparesMemoryWithSources)
  }

  func runLocalAgent(_ turn: Turn) async throws -> LocalAnswer {
    let scope = try AgentScope(turn, model: self)
    guard let plan = scope.localPlan else { throw AgentFailure.invalidPlan }
    agentProgress[turn.id] = AgentProgress(label: "Проверяю доступ")
    let permit = try await AgentDeadline<AgentPermit>().run(for: .seconds(15)) { [self] in
      try await AgentPermit(scope, model: self, cloud: false)
    }
    let run = AgentRun(scope: scope, permit: permit, model: self)
    return try await run.execute(plan)
  }

  func prepareAgent(_ turn: Turn) async throws -> WorkspaceGeneration.Preview {
    let scope = try AgentScope(turn, model: self)
    guard !scope.planInput(model: "").options.isEmpty else { throw AgentFailure.restricted }
    let permit = try await AgentDeadline<AgentPermit>().run(for: .seconds(15)) { [self] in
      try await AgentPermit(scope, model: self, cloud: true)
    }
    guard let access = permit.access, let route = permit.route else { throw GenerationIssue.disabled }
    let run = AgentRun(scope: scope, permit: permit, model: self)
    return .init(id: UUID(), owners: access.owners, provider: route.label, snippets: [],
                 summary: "Модель получит только вопрос и список доступных действий. Голос выполнит план на Mac. Документы, записи и задачи останутся здесь.",
                 send: { approved in
                   let answer = try await run.runCloud(approved: approved)
                   var result = WorkspaceGeneration.Result(text: answer.text, citations: [], insufficient: false)
                   result.agentAnswer = answer
                   return result
                 }, cancel: { run.cancel() })
  }

  func finishAgent(_ id: UUID, answer: LocalAnswer, provider: String?) {
    guard let (i,j) = position(of: id), responding == id, !Task.isCancelled else { discardAgent(id); return }
    let progress = agentProgress.removeValue(forKey: id)
    var message = threads[i].messages[j]
    message.finish(answer)
    message.provider = provider
    message.agentTools = progress?.tools
    message.agentReviewPending = agentReviews[id] == nil ? nil : true
    threads[i].messages[j] = message
  }

  func discardAgent(_ id: UUID) {
    if let progress = agentProgress.removeValue(forKey: id), let (i,j) = position(of: id) {
      threads[i].messages[j].agentTools = progress.tools
    }
    agentReviews[id] = nil
  }

  func stopInactiveAgents(leaving: Bool = false) {
    let ids = threads.enumerated().flatMap { i, thread in
      thread.messages.compactMap { message -> UUID? in
        guard (leaving || i != current), message.status?.pending == true,
              message.mode == .agent || agentProgress[message.id] != nil else { return nil }
        return message.id
      }
    }
    for id in ids { stopReply(id) }
  }
}
