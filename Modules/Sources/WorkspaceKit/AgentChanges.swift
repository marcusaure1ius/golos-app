import Foundation

struct AgentEdit: Identifiable {
  let id = UUID()
  let before: Work?
  var draft: TaskDraft
  var stage: Stage
  var selected = true
  var signature: String?

  init(draft: TaskDraft, before: Work? = nil, signature: String? = nil) {
    self.draft = draft
    self.before = before
    self.stage = before?.stage ?? .planned
    self.signature = signature
  }

  var valid: Bool {
    guard !draft.title.clean.isEmpty, draft.title.count <= 256,
          !draft.assignee.clean.isEmpty, draft.assignee.count <= 80, draft.note.count <= 8000,
          draft.due == TaskDeadline.none || TaskDeadline.date(draft.due) != nil else { return false }
    guard let before else { return true }
    return before.name != draft.title.clean || before.note != draft.note.clean || before.stage != stage ||
      before.who != draft.assignee.clean || before.due != draft.due
  }

  static func key(_ title: String) -> String {
    LocalQuestion.words(LocalQuestion.normalize(title)).joined(separator: " ")
  }
}

@MainActor @Observable final class AgentReview: Identifiable {
  let id: UUID
  let project: UUID
  let name: String
  let before: [Work]
  let permit: AgentPermit
  let sources: [Attachment]
  let memoryLinks: [Attachment]
  let recent: AgentMeeting.Window?
  let manualTexts: [UUID: String]
  let membership: UUID?
  var edits: [AgentEdit]
  var saving = false
  var failed: String?
  static let noteHint = "Проверь фрагмент и отредактируй запись перед сохранением."

  func finishMessage(_ message: inout Conversation.Exchange) {
    message.agentReviewPending = nil
    if !memoryLinks.isEmpty, message.answer.hasSuffix(Self.noteHint) {
      let clean = String(message.answer.dropLast(Self.noteHint.count)).clean
      message.answer = clean.isEmpty ? "Источник для памяти проекта." : clean
    } else if let change = edits.first, edits.count == 1 {
      if let task = change.before, message.answer == "Проверь изменения в **\(task.code)**." {
        message.answer = "Изменения для **\(task.code)**."
      } else if message.answer == "Проверь новую задачу перед сохранением." {
        message.answer = "Новая задача."
      }
    }
  }

  init(run: AgentRun) {
    id = run.turn.id
    project = run.scope.project
    name = run.model.name
    before = run.model.work
    permit = run.permit
    sources = run.references + run.transcriptPins + run.scope.turn.targets
    memoryLinks = run.memoryLinks
    recent = run.recent
    manualTexts = run.manualTexts
    membership = run.scope.membership
    edits = run.changes
  }

  var selected: [AgentEdit] { edits.filter(\.selected) }
  var duplicate: Bool {
    let active = selected
    var titles = Set(before.filter { task in !active.contains { $0.before?.id == task.id } }.map { AgentEdit.key($0.name) })
    for edit in active {
      if !titles.insert(AgentEdit.key(edit.draft.title)).inserted { return true }
      if let id = edit.signature, before.contains(where: { $0.agentSignature == id }) { return true }
    }
    return false
  }
  var canApply: Bool { !saving && failed == nil && !duplicate && !selected.isEmpty && selected.allSatisfy(\.valid) }

  func check(_ model: Model) throws {
    try Task.checkCancellation()
    try recent?.check(model)
    guard model.agentReviews[id] === self, model.uid == project, model.name == name, !model.demo,
          model.host?.membershipRevision == membership, model.host?.m === model || model.host == nil,
          model.linked || permit.service == nil, model.host?.busy != true, model.host?.blocked != true,
          model.work == before, let (i,j) = model.position(of: id), model.current == i,
          model.threads[i].messages[j].agentReviewPending == true, model.canCite(sources),
          manualTexts.allSatisfy({ key, text in model.meetings.contains { $0.id == key && $0.text == text } })
    else { throw AgentFailure.stale }
  }

  func validate(_ model: Model) async throws {
    try await AgentDeadline<Void>().run(for: .seconds(15)) { [self] in try await verify(model) }
    try check(model)
  }

  private func verify(_ model: Model) async throws {
    try check(model)
    if let library = model.knowledge {
      let docs = Set(sources.compactMap(\.document))
      for doc in docs {
        let pages = try await library.read(project, doc)
        let ids = Set(pages.map(\.id))
        guard !pages.isEmpty, sources.filter({ $0.document == doc }).compactMap(\.segmentKey).allSatisfy(ids.contains)
        else { throw AgentFailure.stale }
        try check(model)
      }
    }
    try await permit.validate(additional: sources)
    try check(model)
  }

  func apply(to model: Model) async {
    guard canApply else { return }
    saving = true
    defer { saving = false }
    do {
      try await validate(model)
      guard !duplicate, !selected.isEmpty, selected.allSatisfy(\.valid), let (i,j) = model.position(of: id) else {
        throw AgentFailure.stale
      }
      // Prepare every change in a value copy. One snapshot commits both the
      // cards and the receipt, or restores both if the disk rejected the save.
      var work = before
      var high = max(model.high, before.map(\.id).max() ?? 0)
      var ids: [Int] = []
      for edit in selected {
        var task: Work
        if let old = edit.before { task = old }
        else {
          guard high < Int.max else { throw AgentFailure.save }
          high += 1
          task = Work(id: high, name: "", links: edit.draft.links, origin: id,
                      agentSignature: edit.signature, provenance: edit.draft.links, prefix: "T")
        }
        task.name = edit.draft.title.clean
        task.who = edit.draft.assignee.clean
        task.due = TaskDeadline.freeze(edit.draft.due)
        task.note = edit.draft.note.clean
        task.stage = edit.stage
        if let index = work.firstIndex(where: { $0.id == task.id }) { work[index] = task }
        else { work.append(task) }
        ids.append(task.id)
      }
      let original = model.threads
      let oldHigh = model.high
      model.high = high
      model.work = work
      for edit in selected {
        if let old = edit.before, old.name != edit.draft.title.clean {
          model.renameTask(old.id, to: edit.draft.title.clean)
        }
      }
      model.threads[i].messages[j].agentSavedTasks = ids
      finishMessage(&model.threads[i].messages[j])
      guard model.host?.persist() != false else {
        model.threads = original
        model.work = before
        model.high = oldHigh
        throw AgentFailure.save
      }
      model.agentReviews[id] = nil
    } catch {
      failed = error as? AgentFailure == .save ? AgentFailure.save.errorDescription : AgentFailure.stale.errorDescription
    }
  }

  func cancel(in model: Model) {
    guard !saving, model.agentReviews[id] === self, let (i,j) = model.position(of: id) else { return }
    finishMessage(&model.threads[i].messages[j])
    model.threads[i].messages[j].detail = "Отменено. Изменений нет."
    model.agentReviews[id] = nil
  }
}

extension AgentRun {
  func proposeCreation() throws {
    guard var draft = TaskDraft.command(turn.query.text, now: .now), !draft.title.isEmpty else {
      throw AgentFailure.invalidPlan
    }
    draft.links = TaskDraft.taskLinks(references + turn.targets, project: scope.project)
    changes = [AgentEdit(draft: draft)]
    sections.append("Проверь новую задачу перед сохранением.")
  }

  func proposeUpdate() throws {
    guard scope.update else { throw AgentFailure.restricted }
    if validatedTasks == nil { try listTasks(status: "all") }
    let codes = TaskFilter.codes(in: turn.query.normalized)
    guard tasks.count == 1, let task = tasks.first,
          codes.count == 1 || (codes.isEmpty && turn.selected) else {
      sections.append("Уточни одну задачу. Укажи её номер или прикрепи карточку.")
      return
    }
    var edit = AgentEdit(draft: TaskDraft(title: task.name, note: task.note, assignee: task.who,
                                         due: task.due, links: task.links ?? []), before: task)
    let q = turn.query.normalized
    let raw = turn.query.text.clean
    func suffix(_ pattern: String) -> String? {
      guard let range = raw.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
      return String(raw[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " «»\"."))
    }
    if q.contains("переименуй"), let title = suffix(#"\s+в\s+"#) { edit.draft.title = title }
    else if q.contains("назначь"),
            let person = suffix(codes.isEmpty ? #"\bзадачу\s+(?:на\s+)?"# : #"\b(?:[тt]|ml)[‑–-]\d+\s+(?:на\s+)?"#) {
      edit.draft.assignee = person
    }
    else if q.contains("без срока") { edit.draft.due = TaskDeadline.none }
    else if q.contains("перенеси") || q.contains("срок"),
            let value = suffix(#"\s+(?:на|до|к)\s+"#), let date = TaskDeadline.date(value) {
      edit.draft.due = TaskDeadline.string(date)
    } else if q.contains("в работу") || q.contains("в работе") { edit.stage = .doing }
    else if q.contains("в план") || q.contains("открой заново") { edit.stage = .planned }
    else if AgentScope.marksDone(turn.query) || q.contains("закрой") || q.contains("заверши") || q.contains("готово") {
      edit.stage = .done
    }
    _ = cite(Attachment(task))
    changes = [edit]
    sections.append(edit.valid ? "Проверь изменения в **\(task.code)**." : "Уточни, что изменить в **\(task.code)**.")
  }

  func proposeNote() async throws {
    guard scope.wantsMemory else { throw AgentFailure.restricted }
    if references.isEmpty {
      if turn.selected && turn.targets.allSatisfy({ $0.document != nil }) { try await readDocuments() }
      else if turn.selected && turn.targets.allSatisfy({ $0.recordingID != nil }) { try await readTranscripts() }
    }
    guard !model.noteChoices(in: references).isEmpty else {
      if references.contains(where: \.fromIndex) {
        sections.append("Для памяти нужна постоянная версия файла. В «Источниках» нажми «Добавить файлы», выбери этот файл и прикрепи сохранённый документ к повторному запросу.")
      } else {
        sections.append("Для записи в память выбери документ или запись с расшифровкой из библиотеки проекта.")
      }
      return
    }
    memoryLinks = references
    sections.append(AgentReview.noteHint)
  }
}
