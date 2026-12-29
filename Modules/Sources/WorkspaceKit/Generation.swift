import Foundation

/// The network boundary is owned by the host. WorkspaceKit only receives an
/// expiring local preview. No credential, authorization token or excerpt is
/// encoded in the workspace snapshot.
public struct WorkspaceGeneration {
  public enum Source: Hashable, Sendable {
    case recording(String)
    case document(WorkspaceDocument)
  }

  public struct Request {
    public let question: String
    public let retrieval: String?
    public let evidenceFocus: WorkspaceEvidenceFocus
    public var material: WorkspaceSourceKind? {
      !direct && sources.isEmpty ? LocalQuestion(question).material : nil
    }
    public let project: UUID
    public let projects: Set<UUID>?
    public let sources: [Source]
    /// A source with a pin must never silently fall back to whole-file retrieval.
    public let passages: [WorkspaceMemory.Source]
    public let direct: Bool
    public let short: Bool
    public let summarize: Bool
    public let literal: String?
    public let validate: @MainActor () throws -> Void

    public init(question: String, retrieval: String?, project: UUID, projects: Set<UUID>?,
                sources: [Source], direct: Bool, short: Bool, summarize: Bool = false, literal: String? = nil,
                evidenceFocus: WorkspaceEvidenceFocus? = nil, passages: [WorkspaceMemory.Source] = [],
                validate: @escaping @MainActor () throws -> Void) {
      self.question = question
      self.retrieval = retrieval
      if let evidenceFocus {
        self.evidenceFocus = evidenceFocus
      } else if sources.count == 1, case .document(let doc) = sources[0] {
        self.evidenceFocus = LocalQuestion(question).focused(on: [Attachment(doc)]).evidenceFocus
      } else {
        self.evidenceFocus = WorkspaceEvidenceFocus(question: question)
      }
      self.project = project
      self.projects = projects
      self.sources = sources
      self.passages = passages
      self.direct = direct
      self.short = short
      self.summarize = summarize
      self.literal = literal
      self.validate = validate
    }
  }

  public struct Owner: Identifiable {
    public enum Policy { case denied, ask, allowed }
    let policy: Policy
    public let id: UUID
    let name: String
    public init(id: UUID, name: String, policy: Policy) {
      self.id = id
      self.name = name
      self.policy = policy
    }
  }

  public struct Snippet: Identifiable {
    public let id: String
    let title: String
    let body: String
    let details: String
    public init(id: String, title: String, body: String, details: String) {
      self.id = id
      self.title = title
      self.body = body
      self.details = details
    }
  }

  public struct Reference {
    let label: String
    let owner: UUID
    let match: WorkspaceMatch
    public init(label: String, owner: UUID, match: WorkspaceMatch) {
      self.label = label
      self.owner = owner
      self.match = match
    }
  }

  public struct Result {
    var agentAnswer: LocalAnswer?
    let text: String
    let citations: [Reference]
    let insufficient: Bool
    public init(text: String, citations: [Reference], insufficient: Bool) {
      self.text = text
      self.citations = citations
      self.insufficient = insufficient
    }
  }

  public struct Preview: Identifiable {
    public let id: UUID
    public let owners: [Owner]
    let provider: String
    let snippets: [Snippet]
    let summary: String
    public let send: @MainActor (Set<UUID>) async throws -> Result
    let cancel: @MainActor () -> Void

    public init(id: UUID, owners: [Owner], provider: String, snippets: [Snippet], summary: String,
                send: @escaping @MainActor (Set<UUID>) async throws -> Result,
                cancel: @escaping @MainActor () -> Void) {
      self.id = id
      self.owners = owners
      self.provider = provider
      self.snippets = snippets
      self.summary = summary
      self.send = send
      self.cancel = cancel
    }

    var required: Set<UUID> { Set(owners.filter { $0.policy == .ask }.map(\.id)) }
    var blocked: Bool { owners.isEmpty || owners.contains { $0.policy == .denied } }
    func permissionRoute(current: UUID) -> WorkspaceDestination {
      let ids = owners.filter { $0.policy == .denied }.map(\.id)
      return .permissions(Set(ids), ids.contains(current) ? current : ids.first)
    }

  }

  let prepare: @MainActor (Request) async throws -> Preview
  public init(prepare: @escaping @MainActor (Request) async throws -> Preview) { self.prepare = prepare }
}

enum ReplyMode: String, Codable {
  case local, sources, direct, agent
  var title: String {
    switch self {
    case .local: "На Mac"
    case .agent: "Агент"
    case .sources: "По источникам"
    case .direct: "Без источников"
    }
  }
}

/// Only authentication failures have a remedy on the connections page.
/// Search errors and cancelled previews should not suggest changing a key.
public protocol WorkspaceConnectionError: Error {
  var requiresConnectionSettings: Bool { get }
}

extension Attachment {
  var isLibrarySource: Bool { document != nil || recordingID != nil }

  var hasPassage: Bool {
    segmentKey != nil || recordingDigest != nil || recordingFragment != nil ||
      (recordingID != nil && stamp != nil) || documentHighlight != nil
  }

  /// Reuse the same immutable passage identity for notes and for model requests.
  var pinnedSource: WorkspaceMemory.Source? {
    guard let key = segmentKey, !key.isEmpty else { return nil }
    if let file = document { return .document(file, fragment: key) }
    guard let id = recordingID, let digest = recordingDigest, !digest.isEmpty else { return nil }
    let parts = key.split(separator: "#", omittingEmptySubsequences: false)
    guard parts.count == 2, let start = Double(parts[0]), start.isFinite, start >= 0,
          let ordinal = Int(parts[1]), ordinal >= 0 else { return nil }
    return .recording(id: id, start: start, lineDigest: digest, fragment: recordingFragment)
  }
}

enum GenerationIssue: LocalizedError {
  case localOnly, needsProject, incompatible, cancelled, disabled, missingMeeting, incompatibleAgent
  var errorDescription: String? {
    switch self {
    case .incompatibleAgent: "Выбери один проект. Разовые файлы доступны через поиск на Mac."
    case .missingMeeting: "В этой области пока нет готовых расшифровок. Открой раздел «Встречи»."
    case .localOnly:
      "Задачи, тексты из папок, разовые вложения и добавленные вручную расшифровки можно искать на этом Mac. Для ответа модели выбери документ или запись из библиотеки проекта."
    case .needsProject: "Выбери проект с настройками доступа в библиотеке."
    case .incompatible: "В этом режиме модель получит только твой вопрос. Убери вложения или выбери ответ на Mac."
    case .cancelled: "Проект или материалы изменились. Подготовь вопрос заново."
    case .disabled: "Не удалось открыть библиотеку. Можно продолжить поиск на этом Mac."
    }
  }
}

extension Model {
  var replyMode: ReplyMode {
    get {
      let mode = threads[current].replyMode ?? .local
      return draftIssue(for: mode) == nil ? mode : .local
    }
    set {
      guard let problem = draftIssue(for: newValue) else {
        threads[current].replyMode = newValue
        return
      }
      warning = problem.localizedDescription
    }
  }

  /// Check visible draft choices before consuming a question. The generation
  /// service separately validates resolved sources and permissions at send.
  func draftIssue(for mode: ReplyMode) -> GenerationIssue? {
    let files = threads[current].attachments
    switch mode {
    case .local: return nil
    case .agent:
      guard !demo, linked, knowledge?.agent != nil else { return .needsProject }
      guard scope != "Все проекты" || !files.isEmpty else { return .incompatibleAgent }
      return files.allSatisfy { ($0.ownerID == nil || $0.ownerID == uid) &&
        ($0.url == nil || $0.fromIndex) } ? nil : .incompatibleAgent
    case .direct: return files.isEmpty ? nil : .incompatible
    case .sources:
      if files.isEmpty {
        return scope == "Только задачи" || scope == "Только встреча" ? .localOnly : nil
      }
      return files.allSatisfy {
        ($0.ownerID == nil || $0.ownerID == uid) && $0.isLibrarySource
      } ? nil : .localOnly
    }
  }

  var connectedIDs: Set<UUID> {
    guard let host else { return linked ? [uid] : [] }
    return Set(host.projects.filter(\.linked).map(\.uid))
  }

  func owner(_ id: UUID) -> Model? {
    if id == uid { return self }
    return host?.projects.first { $0.uid == id && $0.linked }
  }

  func routed(_ ref: Attachment, in project: Model) -> Attachment {
    var copy = ref
    if project !== self {
      copy.ownerID = project.uid
      copy.name = project.name + " · " + ref.name
    }
    return copy
  }

  func newestMeeting(acrossProjects: Bool) -> (owner: Model, link: Attachment)? {
    let candidates = acrossProjects ? host?.projects.filter { $0.linked } ?? [self] : [self]
    let recent: [(Date, Model, Attachment)] = candidates.compactMap { project in
      let manual = project.meetings.max { $0.date < $1.date }
      if let record = project.recordings.first, record.date >= (manual?.date ?? .distantPast) {
        return (record.date, project, Attachment(record))
      }
      if let manual { return (manual.date, project, Attachment(manual)) }
      return nil
    }
    guard let hit = recent.max(by: { $0.0 < $1.0 }) else { return nil }
    return (hit.1, hit.2)
  }

  func prepareGeneration(_ turn: Turn, mode: ReplyMode) async throws -> WorkspaceGeneration.Preview {
    if mode == .agent { return try await prepareAgent(turn) }
    guard let service = knowledge?.generation else { throw GenerationIssue.disabled }
    guard linked, !demo else { throw GenerationIssue.needsProject }
    let direct = mode == .direct
    if direct && !turn.targets.isEmpty { throw GenerationIssue.incompatible }
    if !direct && turn.targets.isEmpty && turn.scope == "Только задачи" { throw GenerationIssue.localOnly }
    let group = !direct && !turn.selected && turn.scope == "Все проекты" ? connectedIDs : nil
    let useLatest = !direct && !turn.selected && turn.query.latestMeeting
    var targets = turn.targets
    if useLatest {
      guard let latest = newestMeeting(acrossProjects: group != nil) else { throw GenerationIssue.missingMeeting }
      targets = [latest.link]
    } else if !direct && !turn.selected && group == nil && turn.query.summary &&
              LocalQuestion.has(turn.query.normalized, ["документ", "файл"]) {
      let named = availableDocuments.filter {
        $0.title.count >= 3 && turn.query.normalized.contains(LocalQuestion.normalize($0.title))
      }
      if named.count == 1 { targets = [Attachment(named[0])] }
      else if availableDocuments.count == 1 && turn.query.terms.isEmpty && docs.isEmpty {
        targets = [Attachment(availableDocuments[0])]
      }
    }
    let sources: [WorkspaceGeneration.Source] = try targets.map { ref in
      guard ref.ownerID == nil || ref.ownerID == uid else { throw GenerationIssue.localOnly }
      if let doc = ref.document { return .document(doc) }
      if let event = ref.recordingID { return .recording(event) }
      throw GenerationIssue.localOnly
    }
    let passages = try targets.filter(\.hasPassage).map { ref in
      guard let pin = ref.pinnedSource else { throw GenerationIssue.cancelled }
      return pin
    }
    let generation = host?.membershipRevision
    let pins = targets
    let focus = turn.query.focused(on: pins)
    let summarizesFile = focus.summary && focus.literal == nil && focus.terms.isEmpty
    let request = WorkspaceGeneration.Request(
      question: turn.query.text, retrieval: focus.lookupText ?? String(focus.text.prefix(240)),
      project: uid, projects: group, sources: sources, direct: direct, short: turn.query.short,
      summarize: summarizesFile, literal: focus.literal, evidenceFocus: focus.evidenceFocus, passages: passages,
      validate: { [weak self] in
        try Task.checkCancellation()
        guard let self, self.linked, self.position(of: turn.id) != nil,
              group == nil || (self.connectedIDs == group && self.host?.membershipRevision == generation) else { throw GenerationIssue.cancelled }
        if useLatest {
          guard self.newestMeeting(acrossProjects: group != nil)?.link.identity == pins.first?.identity else {
            throw GenerationIssue.cancelled
          }
        } else if !self.canCite(pins) { throw GenerationIssue.cancelled }
      })
    try request.validate()
    let preview = try await service.prepare(request)
    do {
      try request.validate()
      guard preview.owners.contains(where: { $0.id == uid }),
            direct == preview.snippets.isEmpty else { throw GenerationIssue.cancelled }
    } catch { preview.cancel(); throw error }
    return preview
  }

  func confirmGeneration(_ id: UUID, previewID: UUID, approved: Set<UUID>) {
    guard let (i, j) = position(of: id), current == i, responding == id,
          threads[i].messages[j].status == .prepared, let preview = previews[id],
          preview.id == previewID, !preview.blocked, approved == preview.required else { return }
    // Consume the UI action synchronously before any async permission check.
    threads[i].messages[j].status = .generating
    answerTasks[id] = Task { [weak self] in
      guard let self else { return }
      defer {
        self.answerTasks.removeValue(forKey: id)
        self.previews.removeValue(forKey: id)?.cancel()
      }
      do {
        try Task.checkCancellation()
        let result = try await preview.send(approved)
        try Task.checkCancellation()
        guard let (i, j) = self.position(of: id), self.threads[i].messages[j].status == .generating else { return }
        if let answer = result.agentAnswer {
          self.finishAgent(id, answer: answer, provider: preview.provider)
          return
        }
        let sources = try result.citations.map { citation in
          guard let owner = self.owner(citation.owner), let ref = owner.resolve(citation.match) else {
            throw LocalReadError.sourceUnavailable
          }
          var link = self.routed(ref, in: owner)
          link.name = "[\(citation.label)] " + link.name
          return link
        }
        guard self.canCite(sources) else { throw LocalReadError.sourceUnavailable }
        let note = result.insufficient ? "В выбранных фрагментах недостаточно сведений." : nil
        self.threads[i].messages[j].finish(.init(text: result.text, sources: sources, note: note))
        self.threads[i].messages[j].provider = preview.provider
      } catch is CancellationError { self.stopReply(id) }
      catch { self.failReply(id, error: error) }
    }
  }

  func failReply(_ id: UUID, error: Error) {
    discardAgent(id)
    guard !Task.isCancelled, let (i, j) = position(of: id),
          threads[i].messages[j].status?.pending == true else { return }
    threads[i].messages[j].answer = (error as? LocalizedError)?.errorDescription
      ?? "Не удалось получить ответ. Проверь доступ и попробуй ещё раз."
    threads[i].messages[j].requiresConnectionSettings = (error as? WorkspaceConnectionError)?.requiresConnectionSettings
    threads[i].messages[j].status = .failed
  }
}
