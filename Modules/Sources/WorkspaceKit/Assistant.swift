import Foundation

enum ReplyStatus: String, Codable {
  case reading, stopped, failed, generating, prepared
  var pending: Bool { self == .reading || self == .generating || self == .prepared }
}

struct Turn {
  var id: UUID
  var query: LocalQuestion
  let files: [Attachment]
  let targets: [Attachment]
  let scope: String
  var selected: Bool { !targets.isEmpty }
}

extension Model {
  var briefMenuTitle: String {
    switch scope {
    case "Только задачи": "Сводка по задачам"
    case "Только встреча": "Сводка по встрече"
    default: "Сводка проекта"
    }
  }

  func startProjectBrief() {
    guard !validatingNotice, !importing else { return }
    if scope == "Только встреча", !meetings.contains(where: { $0.id == scopeMeeting }) {
      warning = "Сначала выбери встречу в области поиска."
      return
    }
    newChat()
    threads[current].draft = "Дай сводку по проекту"
    threads[current].replyMode = .local
    // The project menu may narrow a cross-project query for one turn.
    // Never overwrite a saved scope or discard an explicit meeting.
    sendVerified(using: .local, projectBrief: true)
  }

  func send(using override: ReplyMode? = nil) {
    guard !validatingNotice else { return }
    let thread = threads[current]
    guard case .insight(let owner, let key) = thread.alertID else { sendVerified(using: override); return }
    let previous = insights?.memoryRevision
    let mode = override ?? replyMode
    validatingNotice = true
    Task {
      defer { validatingNotice = false }
      do {
        let fresh = try await analyzeProject()
        guard uid == owner, fresh.memoryRevision == previous,
              let row = fresh.rows.first(where: { $0.id == key }), row.discussion == thread.alertText,
              threads[current].id == thread.id, threads[current].draft == thread.draft,
              threads[current].attachments == thread.attachments, threads[current].alertID == thread.alertID,
              (override ?? replyMode) == mode, host == nil || host?.m === self else { throw InsightProblem.stale }
        insights = fresh
        guard notice(for: threads[current]) == row.discussion else { throw InsightProblem.stale }
        sendVerified(using: override)
      } catch {
        warning = "Предложение изменилось. Открой его заново или убери материалы из черновика."
      }
    }
  }

  private func sendVerified(using override: ReplyMode?, projectBrief: Bool = false) {
    let scope = projectBrief && self.scope == "Все проекты" ? "Весь проект" : self.scope
    let i = current
    let thread = threads[i]
    let question = thread.draft.clean
    guard !question.isEmpty, hasAnswerScope, responding == nil, !importing else { return }
    let mode = override ?? replyMode
    if let issue = draftIssue(for: mode) {
      warning = issue.localizedDescription
      return
    }
    var target = mode == .direct ? thread.attachments : resolveTargets(thread)
    var query = LocalQuestion(question, short: length == "Кратко")
    if mode == .local, target.isEmpty, scope == "Весь проект" || scope == "Только задачи",
       let refinement = TaskDateFilter.refinement(query.normalized, in: thread, scope: scope) {
      query = LocalQuestion(refinement, short: query.short)
    }
    if mode != .direct, scope == "Весь проект", target.isEmpty,
       let named = namedSelection(query) {
      target = named
    }
    if mode == .local { query = query.focused(on: target) }
    var message = Conversation.Exchange(question: question, answer: "", files: thread.attachments,
      notice: notice(for: thread), alertID: thread.alertID, status: .reading, selectedSources: target, responseScope: scope, mode: mode)
    let turn = Turn(id: message.id, query: query,
                    files: thread.attachments, targets: target, scope: scope)
    if mode == .local, let answer = immediate(turn) {
      message.finish(answer)
    }
    if ["Новый чат", "Новый диалог"].contains(thread.title) && thread.messages.isEmpty && thread.question.isEmpty {
      let heading = message.proposedTitle ?? question
      threads[i].title = Conversation.initialTitle(heading)
    }
    threads[i].messages.append(message)
    threads[i].alertText = nil
    threads[i].draft = ""
    threads[i].attachments = []
    if mode == .local && override == nil { threads[i].replyMode = .local }
    if message.status == .reading { beginReading(turn, mode: mode) }
  }

  /// An explicit title identifies the source, not the phrase to search
  /// inside it. A quoted phrase without a source noun stays a literal.
  private func namedSelection(_ question: LocalQuestion) -> [Attachment]? {
    guard question.namesSource, let literal = question.literal, !question.latestMeeting else { return nil }
    let focus = LocalQuestion(question.withoutLiteral, short: question.short)
    guard focus.refersToDocument != focus.refersToMeeting,
          !LocalQuestion.has(focus.normalized, ["по слову", "по фразе", "найди фразу", "цитату", "содержит"]) else { return nil }
    let matches: [Attachment]
    if focus.refersToDocument {
      let documents = availableDocuments.filter {
        LocalQuestion.normalize($0.title) == literal || LocalQuestion.normalize($0.filename) == literal
      }
      matches = documents.map { Attachment($0) }
        + docs.filter { LocalQuestion.normalize($0.url.lastPathComponent) == literal }.map { Attachment($0) }
    } else {
      matches = recordings.filter { LocalQuestion.normalize($0.name) == literal }.map { Attachment($0) }
        + meetings.filter { LocalQuestion.normalize($0.name) == literal }.map { Attachment($0) }
    }
    guard matches.count == 1 else { return nil }
    return matches
  }

  private func resolveTargets(_ thread: Conversation) -> [Attachment] {
    if !thread.attachments.isEmpty { return thread.attachments }
    if scope == "Только встреча" {
      if let minute = meetings.first(where: { $0.id == scopeMeeting }) { return [Attachment(minute)] }
      return demo ? [Attachment(.meeting)] : []
    }
    guard scope == "Весь проект", let previous = thread.messages.last,
          previous.status == nil, previous.responseScope == scope else { return [] }
    let next = LocalQuestion(thread.draft)
    let q = next.normalized
    // Continue only an unambiguous question about a single task in this
    // project. A new task number, source or project always wins.
    let taskFilter = TaskFilter(question: next, now: Date())
    if taskFilter.asksAboutLastCard(in: work) {
      let context = previous.citations.isEmpty ? previous.files : previous.citations
      if context.count == 1, let task = context.first, task.kind == .task,
         task.ownerID == nil || task.ownerID == uid { return [task] }
    }
    // Starting a fresh plan must not silently narrow it to the last card
    // or interpret the day of the month as a term in a cited file.
    if taskFilter.asksTasks { return [] }
    guard TaskFilter.codes(in: q).isEmpty, !next.refersToMeeting, !next.refersToDocument,
          !LocalQuestion.has(q, ["последн", "предыдущ", "прошл", "сегодня", "вчера", "свеж", "недавн",
                                    "другой", "другом", "других", "проект", "по всем", "задач", "новейш"]),
          !q.contains(" про "), !q.contains(" по теме "), !q.contains("«"), !q.contains("\"")
    else { return [] }
    let continuing = ["а кто", "а что", "а когда", "а какой", "а срок", "какой срок", "кто ответственный",
                      "подробнее", "расскажи подробнее", "а сколько", "и когда", "а зачем", "что еще", "а где"]
    guard continuing.contains(where: { q == $0 || q.hasPrefix($0 + "?") || q.hasPrefix($0 + " ") }) else { return [] }
    // A short follow-up can retain project references, never reopen a temporary
    // file from a previous turn without another explicit attachment.
    let previousScope = previous.selectedSources.flatMap { $0.isEmpty ? nil : $0 } ?? previous.files
    let candidates = (previous.citations.isEmpty ? previousScope : previous.citations)
      .filter { $0.ownerID == nil || $0.ownerID == uid }
    var seen = Set<Attachment.Identity>()
    return candidates.filter { ref in
      (ref.url == nil || docs.contains(where: { ref.refers(to: $0) })) && seen.insert(ref.identity).inserted
    }.prefix(4).map { ref in
      // A citation points at the answer to the *previous* question. Keep
      // the selected scope instead, including a genuinely pinned passage.
      if let selected = previousScope.first(where: { $0.includesPassage(ref) }) {
        return selected
      }
      if let doc = ref.document { return Attachment(doc) }
      if let id = ref.recordingID, let call = recordings.first(where: { $0.id == id }) { return Attachment(call) }
      if let id = ref.meetingID, let call = meetings.first(where: { $0.id == id }) { return Attachment(call) }
      if let file = docs.first(where: { ref.refers(to: $0) }) { return Attachment(file) }
      return ref
    }
  }

  func position(of id: UUID) -> (Int, Int)? {
    for i in threads.indices {
      if let j = threads[i].messages.firstIndex(where: { $0.id == id }) { return (i, j) }
    }
    return nil
  }

  func stopReply(_ id: UUID) {
    if let (i, j) = position(of: id), threads[i].messages[j].status?.pending != true { return }
    discardAgent(id)
    answerTasks.removeValue(forKey: id)?.cancel()
    previews.removeValue(forKey: id)?.cancel()
    guard let (i, j) = position(of: id), threads[i].messages[j].status?.pending == true else { return }
    threads[i].messages[j].status = .stopped
    threads[i].messages[j].answer = "Запрос остановлен."
    threads[i].messages[j].detail = nil
  }

  func stopAllReplies() {
    for id in Set(answerTasks.keys).union(previews.keys) { stopReply(id) }
  }

  func restoreQuestion(_ id: UUID) {
    guard let (i, j) = position(of: id), i == current else { return }
    let previous = threads[i].messages[j]
    // Restoring a message must not switch a local draft back to OpenRouter.
    let restoredMode = previous.mode == replyMode ? replyMode : .local
    if !threads[i].draft.isEmpty || !threads[i].attachments.isEmpty { newChat() }
    let target = current
    threads[target].draft = previous.question
    threads[target].alertText = previous.notice
    threads[target].attachments = previous.selectedSources ?? previous.files
    threads[target].alertID = previous.alertID
    if threads[target].attachments.isEmpty, let previousScope = previous.responseScope, previousScope != "Только встреча" {
      scope = previousScope
    }
    replyMode = draftIssue(for: restoredMode) == nil ? restoredMode : .local
    focusPrompt += 1
  }

  func reprepare(_ id: UUID, local: Bool) {
    guard let (i, j) = position(of: id), i == current, responding == id,
          threads[i].messages[j].status == .prepared, let previous = previews.removeValue(forKey: id) else { return }
    previous.cancel()
    let message = threads[i].messages[j]
    if local && message.mode == .direct {
      // No scope is shown for direct questions. Bring the user back to the
      // editor to see the actual target before running any local search.
      stopReply(id)
      restoreQuestion(id)
      replyMode = .local
      return
    }
    let mode = local ? ReplyMode.local : message.mode ?? .local
    let targets = message.selectedSources ?? message.files
    let query = LocalQuestion(message.question, short: length == "Кратко")
    let turn = Turn(id: id, query: local ? query.focused(on: targets) : query, files: message.files,
                    targets: targets, scope: message.responseScope ?? "Весь проект")
    if local { replyMode = .local }
    threads[i].messages[j].mode = mode
    threads[i].messages[j].status = .reading
    if local, let result = immediate(turn) { threads[i].messages[j].finish(result) }
    else { beginReading(turn, mode: mode) }
  }

  private func beginReading(_ turn: Turn, mode: ReplyMode) {
    let request = turn.id
    answerTasks[request] = Task { [weak self] in
      guard let self else { return }
      defer { self.answerTasks.removeValue(forKey: request) }
      do {
        try Task.checkCancellation()
        if mode != .local {
          let preview = try await self.prepareGeneration(turn, mode: mode)
          guard !Task.isCancelled, let (i, j) = self.position(of: request),
                self.threads[i].messages[j].status == .reading else { preview.cancel(); return }
          self.previews[request] = preview
          self.threads[i].messages[j].status = .prepared
          return
        }
        if self.needsLocalAgent(turn) {
          let answer = try await self.runLocalAgent(turn)
          try Task.checkCancellation()
          self.finishAgent(request, answer: answer, provider: nil)
          return
        }
        let answer = try await self.retrieve(turn)
        try Task.checkCancellation()
        guard let (i, j) = self.position(of: request), self.threads[i].messages[j].status == .reading else { return }
        guard self.canCite(answer.sources + turn.targets) else { throw LocalReadError.sourceUnavailable }
        self.threads[i].messages[j].finish(answer)
      } catch is CancellationError {
        self.stopReply(request)
      } catch { self.failReply(request, error: error) }
    }
  }

  func canCite(_ links: [Attachment]) -> Bool {
    links.allSatisfy { link in
      if let id = link.ownerID, id != uid {
        guard let project = owner(id) else { return false }
        return project.canCite([link])
      }
      if link.fromIndex { return docs.contains { link.refers(to: $0) } }
      if let document = link.document { return linked && availableDocuments.contains(document) }
      if let recording = link.recordingID {
        guard recordings.contains(where: { $0.id == recording }) else { return false }
        if let revision = link.transcriptRevision { return recordingSource.revision?(uid, recording) == revision }
        return true
      }
      if let event = link.meetingID { return meetings.contains { $0.id == event } }
      if let task = link.taskID { return work.contains { $0.id == task } }
      return true
    }
  }

  private func immediate(_ turn: Turn) -> LocalAnswer? {
    let query = turn.query
    if needsLocalAgent(turn) { return nil }
    if let answer = localAgentAnswer(turn) { return answer }
    if let answer = taskResponse(turn) { return answer }
    if turn.scope == "Все проекты" && !turn.selected { return nil }
    if let sample = sampleResponse(turn) { return sample }
    if turn.targets.count == 1, let id = turn.targets.first?.recordingID,
       !recordings.contains(where: { $0.id == id }) {
      return LocalAnswer(text: "Расшифровка недоступна в этом проекте.")
    }
    if turn.needsMeetingLookup(hasIndex: knowledge != nil) { return nil }
    if !turn.selected && !hasProjectText && !linked {
      if query.normalized.contains("привет") || query.normalized.contains("что ты умеешь") {
        return .init(text: "Могу найти фразу в документах, показать решения со встречи и подготовить задачу. Добавь файлы через **+** или открой **Источники**.")
      }
      return .init(text: "В проекте пока нет материалов для ответа. Прикрепи файл через **+** или добавь встречу.")
    }
    // Tiny local text workspaces do not need a trip through the asynchronous
    // document provider. Both paths use the same scoring and quoting code.
    if knowledge == nil && recordings.isEmpty && docs.reduce(0, { $0 + $1.text.utf8.count }) < 65_536 &&
        meetings.reduce(0, { $0 + $1.text.utf8.count }) < 65_536 {
      let selections = LocalAnswerEngine.searchLocal(query, minutes: meetings, docs: docs, targets: turn.targets)
      return compose(turn, hits: selections, notes: [])
    }
    return nil
  }

  var hasProjectText: Bool {
    !meetings.isEmpty || !docs.isEmpty || !availableDocuments.isEmpty || !recordings.isEmpty
  }

  private func sampleResponse(_ turn: Turn) -> LocalAnswer? {
    guard demo else { return nil }
    let q = turn.query.normalized
    if turn.selected {
      var pieces = [String](), refs = [Attachment]()
      for file in turn.targets {
        if file.kind == .doc {
          pieces.append("В версии 2 признаки рассчитываются **раз в сутки** до 06:00. В документе пока описана ночная выгрузка.")
        } else if file.kind == .meeting, file.recordingID == nil, file.meetingID == nil {
          pieces.append(Self.decision)
          refs = Self.decisionSources
        } else { return nil }
      }
      return .init(text: turn.query.short ? Self.concise(pieces) : pieces.joined(separator: "\n\n"), sources: refs)
    }
    if let source = exampleSources(turn.query.text).first, q.count >= 5 {
      if source == .doc { return .init(text: "> " + Sample.document, sources: [Attachment(.doc)]) }
      if let line = Sample.lines.first(where: { $0.2.localizedCaseInsensitiveContains(turn.query.text) }) {
        return .init(text: "> " + line.2, sources: [.talk(line.0)])
      }
    }
    guard !hasProjectText || LocalQuestion.has(q, ["платеж", "признак", "лимит", "окно наблюдени"]) else { return nil }
    if q.contains("схем") || q.contains("документ") {
      let comparison = "### Что изменилось\n\n| Этап | Расчёт признаков |\n|---|---|\n| Схема, версия 2 | Ночью до 06:00 |\n| Решение команды | В момент платежа |\n\nОбнови этап **после проверки лимитов**. Остальные шаги остаются прежними."
      return .init(text: turn.query.short ? Self.concise([comparison]) : comparison, sources: [.init(.doc), .talk("32:14")])
    }
    if LocalQuestion.has(q, ["встреч", "решил", "платеж", "антон", "модел"]) {
      return .init(text: turn.query.short ? Self.concise([Self.decision]) : Self.decision, sources: Self.decisionSources)
    }
    return nil
  }
}

extension Conversation {
  static func initialTitle(_ input: String) -> String {
    let line = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard line.count > 52 else { return line }
    let prefix = line.prefix(52)
    if let lastSpace = prefix.lastIndex(where: \.isWhitespace),
       prefix.distance(from: prefix.startIndex, to: lastSpace) >= 34 {
      let words = String(prefix[..<lastSpace]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:—-…"))
      if !words.isEmpty { return words + "…" }
    }
    return String(prefix).trimmingCharacters(in: .whitespaces) + "…"
  }
}

extension Conversation.Exchange {
  mutating func finish(_ answer: LocalAnswer) {
    self.answer = answer.text
    citations = answer.sources.map { source in
      var saved = source
      saved.transcriptRevision = nil
      return saved
    }
    detail = answer.note
    proposedTask = answer.proposedTask
    reviewTaskTitle = answer.reviewTaskTitle
    hasExcerptMarkup = answer.hasExcerptMarkup ? true : nil
    memoryProjectID = answer.memoryProjectID
    proposedTitle = answer.proposedTask?.title
    status = nil
  }
}

enum LocalReadError: LocalizedError {
  case sourceUnavailable, noText, unsupported
  var errorDescription: String? {
    switch self {
    case .sourceUnavailable: "Источник изменился или больше не доступен в этом проекте. Выбери его заново."
    case .noText: "В файле не удалось распознать текст."
    case .unsupported: "Не удалось прочитать это вложение. Прикрепи PDF, DOCX, текстовый файл или изображение."
    }
  }
}
