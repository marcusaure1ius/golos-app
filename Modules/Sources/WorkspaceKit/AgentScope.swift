import Foundation

extension Attachment {
  var agentSource: WorkspaceGeneration.Source? {
    if let document { return .document(document) }
    if let recordingID { return .recording(recordingID) }
    return nil
  }
}

/// Tools are derived from the immutable selection, never from a request for
/// more permissions. The host supplies only project IDs already on the turn.
struct AgentScope {
  let turn: Turn
  let project: UUID
  let linked: Bool
  let membership: UUID?
  let allowed: Set<AgentTool>
  let targets: Set<Attachment.Identity>
  let meetingCount: Int?
  let update: Bool
  let wantsMemory: Bool

  static func requestedMeetingCount(_ question: LocalQuestion) -> Int? {
    let q = question.withoutLiteral
    for (count, number) in [(3, "три|трех|трем|тремя|3"), (2, "две|двух|двум|двумя|2"), (1, "одну|одной|одна|1")] {
      if q.range(of: #"\b(?:"# + number + #")\s+(?:последн\p{L}+\s+)?встреч"#, options: .regularExpression) != nil {
        return count
      }
    }
    return question.latestMeeting ? 1 : nil
  }

  static func comparisonCount(_ question: LocalQuestion) -> Int? {
    let q = question.normalized
    guard question.literal == nil, q.contains("встреч"),
          LocalQuestion.has(q, ["задач", "поручен", "договоренност", "обещан", "план"]),
          LocalQuestion.has(q, ["свер", "сравн", "сопостав", "не завел", "не заведен", "не заводил", "пропу", "забыл",
                                "предложи", "составь план", "поручен", "договоренност"]) else { return nil }
    if let count = requestedMeetingCount(question),
       count > 1 || LocalQuestion.has(q, ["свер", "сравн", "сопостав", "забыли", "предложи план"]) { return count }
    return nil
  }

  static func marksDone(_ query: LocalQuestion) -> Bool {
    let command = #/
      (?:пожалуйста,?\s)?(?:отметь|пометь)(?:те)?\s(?:задачу\s)?(?:[тt]|ml)[‑–-][0-9]+
      \s(?:как\s)?(?:выполненн|завершенн|закрыт|готов)(?:ую|ой)[.!]?
      /#
    return query.literal == nil && query.normalized.wholeMatch(of: command) != nil
  }

  static func requestsUpdate(_ query: LocalQuestion) -> Bool {
    if marksDone(query) { return true }
    return query.normalized.range(of: #"^(?:пожалуйста,?\s+)?(?:закрой|заверши|переведи|измени|обнови|переименуй|перенеси|назначь|открой заново|верни в работу)\s+"#,
                           options: .regularExpression) != nil &&
      (!TaskFilter.codes(in: query.normalized).isEmpty || query.normalized.contains("задач"))
  }

  static func requestsNote(_ query: LocalQuestion) -> Bool {
    query.normalized.range(of: #"^(?:пожалуйста,?\s+)?(?:запомни|сохрани в памят\p{L}*|добавь в памят\p{L}*)\b"#,
                           options: .regularExpression) != nil
  }

  @MainActor init(_ turn: Turn, model: Model) throws {
    guard !model.demo, turn.scope != "Все проекты" || turn.selected,
          turn.targets.count <= 12, turn.targets.allSatisfy({ item in
            guard item.ownerID == nil || item.ownerID == model.uid else { return false }
            switch item.kind {
            case .file: return item.document != nil || item.fromIndex
            case .task: return item.taskID != nil
            case .meeting: return item.meetingID != nil || item.recordingID != nil
            default: return false
            }
          }), model.canCite(turn.targets) else { throw AgentFailure.restricted }
    self.turn = turn
    project = model.uid
    membership = model.host?.membershipRevision
    linked = model.linked
    let whole = !turn.selected && turn.scope == "Весь проект"
    let tasks = whole || (!turn.selected && turn.scope == "Только задачи") || turn.targets.contains { $0.taskID != nil }
    let meetings = whole || turn.targets.contains { $0.kind == .meeting }
    let docs = whole || turn.targets.contains { $0.kind == .file }
    targets = Set(turn.targets.map(\.identity))
    meetingCount = Self.comparisonCount(turn.query)
    update = Self.requestsUpdate(turn.query)
    wantsMemory = Self.requestsNote(turn.query)
    var tools = Set<AgentTool>()
    if tasks { tools.insert(.listTasks) }
    if meetings { tools.insert(.readTranscript) }
    if whole {
      tools.formUnion([.listMeetings, .projectContext])
      if linked && model.knowledge?.memory != nil { tools.insert(.searchMemory) }
      if meetingCount != nil { tools.insert(.compareTasks) }
    }
    if turn.query.requestsBrief && (tasks || turn.selected) { tools.insert(.projectContext) }
    if docs { tools.insert(.readDocument) }
    if meetings || docs { tools.insert(.searchSources) }
    if tasks && update { tools.insert(.updateTask) }
    if TaskDraft.command(turn.query.text, now: .now) != nil { tools.insert(.createTask) }
    if wantsMemory && linked && model.knowledge?.memory?.prepare != nil && (meetings || docs) {
      tools.insert(.saveMemory)
    }
    guard !tools.isEmpty else { throw AgentFailure.restricted }
    allowed = tools
  }

  var localPlan: [AgentStep]? {
    if let meetingCount {
      return [.init(.listMeetings, String(meetingCount)), .init(.readTranscript),
              .init(.listTasks, "all"), .init(.compareTasks)]
    }
    if update { return [.init(.listTasks, "all"), .init(.updateTask)] }
    if turn.query.requestsBrief && !wantsMemory { return [.init(.projectContext)] }
    if !turn.selected && turn.query.comparesMemoryWithSources && !wantsMemory {
      return [.init(.searchMemory), .init(.searchSources)]
    }
    if wantsMemory {
      if turn.selected && turn.targets.allSatisfy({ $0.document != nil }) { return [.init(.readDocument), .init(.saveMemory)] }
      if turn.selected && turn.targets.allSatisfy({ $0.recordingID != nil }) { return [.init(.readTranscript), .init(.saveMemory)] }
      return [.init(.searchSources), .init(.saveMemory)]
    }
    return nil
  }

  func planInput(model: String) -> AgentPlanInput {
    .init(question: turn.query.text, model: model, allowed: allowed, attached: turn.selected)
  }

  @MainActor func check(_ model: Model, links: [Attachment] = []) throws {
    try Task.checkCancellation()
    guard project == model.uid, linked == model.linked, !model.demo,
          model.host?.membershipRevision == membership, model.host?.m === model || model.host == nil,
          model.position(of: turn.id)?.0 == model.current, model.responding == turn.id,
          model.canCite(turn.targets + links), links.allSatisfy({ ref in
            (ref.ownerID == nil || ref.ownerID == project) && (targets.isEmpty || turn.targets.contains { $0.includesPassage(ref) })
          }) else { throw AgentFailure.stale }
  }
}

extension WorkspaceAgentService.Access {
  func same(as previous: Self) -> Bool {
    revision == previous.revision && owners.count == previous.owners.count &&
      zip(owners, previous.owners).allSatisfy { a, b in a.id == b.id && a.name == b.name && a.policy == b.policy }
  }
}

@MainActor final class AgentPermit {
  let project: UUID
  let selection: Set<WorkspaceGeneration.Source>
  let access: WorkspaceAgentService.Access?
  let service: WorkspaceAgentService?
  let route: ModelRoute?
  var modelName: String? { route?.model }
  let expires: ContinuousClock.Instant
  private(set) var used = false

  init(_ scope: AgentScope, model: Model, cloud: Bool, lifetime: Duration = .seconds(300)) async throws {
    project = scope.project
    selection = Set(scope.turn.targets.compactMap(\.agentSource))
    service = model.linked ? model.knowledge?.agent : nil
    route = cloud ? service?.route() : nil
    guard !cloud || (service != nil && route != nil) else { throw GenerationIssue.disabled }
    expires = .now.advanced(by: lifetime)
    access = try await service?.authorize(project, selection)
    if let access, !access.owners.contains(where: { $0.id == project }) { throw AgentFailure.restricted }
    try scope.check(model)
  }

  func consume(_ approvals: Set<UUID>) throws {
    guard !used, let access, !access.owners.contains(where: { $0.policy == .denied }),
          approvals == Set(access.owners.filter { $0.policy == .ask }.map(\.id)) else { throw AgentFailure.restricted }
    used = true
  }

  func validate(additional: [Attachment] = []) async throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < expires else { throw AgentFailure.expired }
    guard let service, let access else { return }
    let now = try await service.authorize(project, selection)
    guard now.same(as: access) else { throw AgentFailure.expired }
    let all = selection.union(additional.compactMap(\.agentSource))
    if all != selection {
      let checked = try await service.authorize(project, all)
      guard checked.revision == now.revision else { throw AgentFailure.expired }
    }
    try Task.checkCancellation()
    guard ContinuousClock.now < expires, route == nil || route == service.route() else { throw AgentFailure.expired }
  }
}
