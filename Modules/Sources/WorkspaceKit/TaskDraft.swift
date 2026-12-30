import Foundation

struct TaskDraft: Codable {
  var title = "" { didSet { if oldValue != title { offer = nil } } }
  var note = "" { didSet { if oldValue != note { offer = nil } } }
  var assignee = "Я" { didSet { if oldValue != assignee { offer = nil } } }
  var due = TaskDeadline.none { didSet { if oldValue != due { offer = nil } } }
  var offer: FieldOffer?
  var links: [Attachment] = [] {
    didSet { if !oldValue.isEmpty && oldValue != links { offer = nil } }
  }
  var origin: UUID?
  // Removing a chip changes presentation, never the permissions of a quote.
  var provenance: [Attachment]?
  var reviewing = false

  var hasContent: Bool {
    !title.clean.isEmpty || !note.clean.isEmpty || assignee != "Я" || due != TaskDeadline.none ||
      !links.isEmpty || origin != nil
  }

  /// Only explicit creation requests produce a suggestion. Quoted text and
  /// unmatched dates stay in the editable title instead of being discarded.
  static func command(_ question: String, now: Date) -> TaskDraft? {
    let command = #"(?i)^\s*(?:пожалуйста,?\s+)?(?:(?:создай|создать|добавь|добавить|поставь|заведи)\s+(?:мне\s+)?задачу|новая\s+задача)(?=$|[\s:—-])[\s:—-]*"#
    guard let prefix = question.range(of: command, options: .regularExpression) else { return nil }
    var draft = TaskDraft()
    var text = String(question[prefix.upperBound...]).clean
    let when = #"(?i)(?:\s+|[,;]\s*)(?:(?:срок|дедлайн)\s*[:—-]?\s+)?(?:(?:до|к|ко|на|в|во|по)\s+)?(?:сегодня|завтра|послезавтра|через\s+(?:день|неделю|две недели|\d{1,4}\s+(?:день|дня|дней|неделю|недели|недель))|\d{4}-\d{2}-\d{2}|(?:понедельник|вторник|сред|четверг|пятниц|суббот|воскресень)[\p{L}]*|\d{1,2}(?:\.\d{1,2}(?:\.\d{4})?|\s+[\p{L}]{3,10}(?:\s+\d{4})?))\.?$"#
    func readDue() {
      guard draft.due == TaskDeadline.none,
            let range = text.range(of: when, options: .regularExpression) else { return }
      let field = String(text[range]).trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
      // A bare version or decimal (e.g. 2.1) is not a deadline.
      guard !TaskDeadline.bareDecimal(field) else { return }
      let spec = field
        .replacingOccurrences(of: #"(?i)^(срок|дедлайн)\s*[:—-]?\s+"#, with: "", options: .regularExpression)
      if let date = TaskDeadline.date(spec, now: now), !String(text[..<range.lowerBound]).clean.isEmpty {
        draft.due = TaskDeadline.string(date)
        text = String(text[..<range.lowerBound]).clean
      }
    }
    readDue()
    // A person has to be named explicitly. Do not infer an owner from a mention.
    let person = #"(?i)[,\n;]\s*(?:исполнитель|ответственный|ответственная)\s*[:—-]?\s+[\p{L}][\p{L}.' -]{0,64}$"#
    if let range = text.range(of: person, options: .regularExpression) {
      let name = String(text[range]).replacingOccurrences(
        of: #"(?i)^[,\n;]\s*(?:исполнитель|ответственный|ответственная)\s*[:—-]?\s+"#,
        with: "", options: .regularExpression).clean
      if !name.isEmpty { draft.assignee = name; text = String(text[..<range.lowerBound]).clean }
    }
    readDue()
    // Only unwrap a single complete title. A date or assignee inside
    // the quotes must stay part of the name, even with terminal punctuation.
    let quotedTitle = #/(?i)(?:(?:с|под)\s+названием\s+)?(?:«([^«»]*)»|“([^“”]*)”|"([^"]*)")[.!]?/#
    if let match = text.wholeMatch(of: quotedTitle), let title = match.1 ?? match.2 ?? match.3 {
      text = String(title).clean
    }
    let lines = text.split(maxSplits: 1, whereSeparator: \.isNewline)
    draft.title = lines.first.map { String($0).clean } ?? ""
    if lines.count > 1 { draft.note = String(lines[1]).clean }
    return draft
  }

  /// The same material can reach a task both as a question attachment
  /// and as a citation. Preserve the exact locations, owner and revision.
  static func taskLinks(_ items: [Attachment], project: UUID) -> [Attachment] {
    func precise(_ item: Attachment) -> Bool {
      item.segmentKey != nil || item.stamp != nil || item.documentHighlight != nil || item.recordingFragment != nil
    }
    let citations = items.filter(precise)
    var seen = Set<Attachment>()
    return items.filter { item in
      guard seen.insert(item).inserted else { return false }
      if precise(item) { return true }
      if case .sample = item.identity { return true }
      return !citations.contains { ref in
        ref.identity == item.identity && (ref.ownerID ?? project) == (item.ownerID ?? project) &&
          ref.localRevision == item.localRevision &&
          (item.recordingDigest == nil || item.recordingDigest == ref.recordingDigest) &&
          (item.transcriptRevision == nil || item.transcriptRevision == ref.transcriptRevision)
      }
    }
  }

  /// Remove only the wrappers added by LocalAnswerEngine around excerpts.
  /// Source lines are literal data, including any nested Markdown or operators.
  static func noteForLocalAnswer(_ text: String) -> String {
    let lines = text.components(separatedBy: "\n")
    var note = [String]()
    var i = 0
    while i < lines.count {
      let line = lines[i]
      if line.hasPrefix("> ") {
        note.append(String(line.dropFirst(2)))
      } else if line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4,
                i + 2 < lines.count, lines[i + 1].isEmpty,
                lines[i + 2].hasPrefix("> ") || lines[i + 2].hasPrefix("Из встречи «") {
        note.append(String(line.dropFirst(2).dropLast(2)))
        i += 1
      } else {
        note.append(line)
      }
      i += 1
    }
    return note.joined(separator: "\n")
  }

  static func suggestedTitle(from markdown: String) -> String {
    let lines = markdown.split(whereSeparator: \.isNewline).map {
      String($0).replacingOccurrences(of: #"^\s*(?:[>#*\-• ]+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "[ ] ", with: "").clean
    }.filter { !$0.isEmpty }
    let first = lines.first { !$0.hasPrefix("Из встречи «") && !$0.hasSuffix("»") && !$0.hasPrefix("|") } ?? lines.first ?? ""
    let action = first.replacingOccurrences(
      of: #"(?i)^(?:(?:на встрече\s+)?(?:решили|договорились|нужно|надо|необходимо|предлагаю)\s+)"#,
      with: "", options: .regularExpression)
    let sentence = action.components(separatedBy: ". ").first ?? action
    var title = String(sentence.prefix(96)).clean
    if sentence.count > 96, let split = title.lastIndex(of: " ") { title = String(title[..<split]) }
    if title.hasSuffix(".") { title.removeLast() }
    return title.prefix(1).uppercased() + String(title.dropFirst())
  }
}

struct TaskTitleEdit {
  private(set) var text: String?
  private var original: String?

  mutating func update(_ input: String, original value: String) -> String {
    if original == nil { original = value }
    text = input
    return input.clean.isEmpty ? (original ?? value) : input
  }
}

enum TaskTarget: Equatable {
  case draft
  case agent(UUID, UUID)
  case existing(Int)
}

extension Model {
  var draftTask: String {
    get { taskDraft.title }
    set { taskDraft.title = newValue }
  }
  var fromAnswer: String {
    get { taskDraft.note }
    set { taskDraft.note = newValue }
  }
  var links: [Attachment] {
    get { taskDraft.links }
    set { taskDraft.links = newValue }
  }
  var reviewing: Bool { taskDraft.reviewing }

  func due(for target: TaskTarget) -> String {
    switch target {
    case .draft: taskDraft.due
    case .agent(let review, let item): agentReviews[review]?.edits.first { $0.id == item }?.draft.due ?? TaskDeadline.none
    case .existing(let id): work.first { $0.id == id }?.due ?? TaskDeadline.none
    }
  }
  func setDue(_ value: String, for target: TaskTarget, now: Date = Date()) {
    let absolute = TaskDeadline.freeze(value, now: now)
    switch target {
    case .draft: taskDraft.due = absolute
    case .agent(let review, let item):
      if let value = agentReviews[review], !value.saving, let i = value.edits.firstIndex(where: { $0.id == item }) {
        value.edits[i].draft.due = absolute
      }
    case .existing(let id):
      if let i = work.firstIndex(where: { $0.id == id }) { work[i].due = absolute }
    }
  }
  func person(for target: TaskTarget) -> String {
    switch target {
    case .draft: taskDraft.assignee
    case .agent(let review, let item): agentReviews[review]?.edits.first { $0.id == item }?.draft.assignee ?? "Без исполнителя"
    case .existing(let id): work.first { $0.id == id }?.who ?? "Без исполнителя"
    }
  }
  func renameTask(_ id: Int, to input: String) {
    guard !input.clean.isEmpty, let i = work.firstIndex(where: { $0.id == id }) else { return }
    work[i].name = input.clean
    for i in threads.indices {
      for j in threads[i].attachments.indices {
        let link = threads[i].attachments[j]
        if link.taskID == id && (link.ownerID == nil || link.ownerID == uid) {
          threads[i].attachments[j].name = input.clean
        }
      }
    }
  }

  func assign(_ input: String, to target: TaskTarget) {
    let person = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !person.isEmpty, person.count <= 80 else { return }
    switch target {
    case .draft: taskDraft.assignee = person
    case .agent(let review, let item):
      if let value = agentReviews[review], !value.saving, let i = value.edits.firstIndex(where: { $0.id == item }) {
        value.edits[i].draft.assignee = person
      }
    case .existing(let id):
      if let i = work.firstIndex(where: { $0.id == id }) { work[i].who = person }
    }
  }
  var assignees: [String] {
    var seen = Set(["я", "без исполнителя"])
    let people = (work.map(\.who) + [taskDraft.assignee]).filter {
      !$0.clean.isEmpty && seen.insert(LocalQuestion.normalize($0)).inserted
    }
    return ["Я"] + people.sorted { $0.localizedStandardCompare($1) == .orderedAscending } + ["Без исполнителя"]
  }

  func taskFrom(_ origin: UUID?) -> Work? {
    guard let origin else { return nil }
    return work.first { $0.origin == origin }
  }
  func originThread(_ origin: UUID) -> Int? {
    threads.firstIndex { $0.token == origin || $0.messages.contains { $0.id == origin } }
  }
  func openOrigin(_ origin: UUID) {
    guard let index = originThread(origin) else { return }
    let currentWork = selected
    show(index)
    if work.indices.contains(currentWork) { selected = currentWork }
    if compact { right = false }
    focusedAnswer = origin
  }

  func displayedAnswer(_ message: Conversation.Exchange) -> String {
    guard let proposed = message.proposedTitle else { return message.answer }
    if let task = taskFrom(message.id) { return "Задача **\(task.code) · \(task.name)** создана." }
    if adding && taskDraft.origin == message.id {
      let title = taskDraft.title.clean.isEmpty ? "Без названия" : taskDraft.title.clean
      return "Черновик задачи\n\n**\(title)**\n\n\(taskDraft.assignee) · \(taskDraft.due.lowercased())"
    }
    // The old prototype stored a string only and no link to a task.
    if message.proposedTask == nil { return "Черновик задачи\n\n**\(proposed)**" }
    return message.answer
  }
  func reviewProposal(_ message: Conversation.Exchange) {
    guard let title = message.proposedTitle else { return }
    let sources = message.citations + message.files + (message.selectedSources ?? [])
    propose(title, sources, origin: message.id, suggestion: message.proposedTask ?? TaskDraft(title: title))
  }

  func propose(_ text: String, _ refs: [Attachment], origin: UUID? = nil, suggestion: TaskDraft? = nil) {
    if let item = taskFrom(origin) { view(Attachment(item)); return }
    if adding && taskDraft.hasContent {
      if taskDraft.origin != origin || origin == nil { warning = "Сначала создай задачу из открытого черновика или отмени его." }
      newTask()
      return
    }
    let reply = origin.flatMap { id in
      threads[current].messages.first { $0.id == id && $0.answer == text }
    }
    let reviewTitle = reply?.reviewTaskTitle
    let scheme = reviewTitle == nil && demo && text.lowercased().contains("схем")
    let sources = TaskDraft.taskLinks(refs, project: uid)
    let quote = suggestion == nil && reviewTitle == nil && !scheme && origin != nil && sources.count == 1
      ? TaskDraft.quotedAssignment(text, now: Date()) : nil
    var draft = suggestion ?? quote ?? TaskDraft(
      title: reviewTitle ?? (scheme ? "Обновить схему расчёта признаков" : TaskDraft.suggestedTitle(from: text)),
      note: reply?.mode == .local && reply?.hasExcerptMarkup == true ? TaskDraft.noteForLocalAnswer(text) : text)
    draft.links = sources
    draft.provenance = refs.isEmpty ? nil : refs
    draft.origin = origin
    draft.reviewing = true
    taskDraft = draft
    newTask()
  }
}
