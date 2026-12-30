import Foundation

extension Work {
  var distinctNote: String { note.clean == name.clean ? "" : note.clean }
  var contextText: String {
    let lines = [name, stage.rawValue, "Исполнитель — \(who). Срок — \(due.lowercased()).", distinctNote]
      + parts.map { ($0.done ? "Готово · " : "В работе · ") + $0.name }
    return lines.filter { !$0.isEmpty }.joined(separator: "\n")
  }
  var summary: String {
    let progress = parts.isEmpty ? "" : " · \(completed)/\(parts.count)"
    return "**\(code)**  \(name)\n\n\(stage.rawValue)\(progress). Исполнитель — \(who). Срок — \(due.lowercased())." +
      (distinctNote.isEmpty ? "" : "\n\n" + String(distinctNote.prefix(480)))
  }
}

struct TaskFilter {
  private static let unfinished = ["незакрыт", "незаверш", "невыполн"]
  let question: LocalQuestion
  let now: Date
  var text: String { question.withoutLiteral }
  let words: [String]
  let completed: Bool
  let open: Bool
  init(question: LocalQuestion, now: Date) {
    self.question = question
    self.now = now
    let text = question.withoutLiteral
    words = LocalQuestion.words(text)
    open = LocalQuestion.has(text, Self.unfinished + [
                                    "не выполнен", "не заверш", "не закрыт", "не готов", "не сделан", "еще сделать", "осталось", "остались", "открыт",
                                    "нужно закрыть", "надо закрыть", "нужно сделать", "нужно выполнить", "нужно завершить"])
    // "Нужно закрыть" asks about work to do. Match completed forms only.
    completed = !open && words.contains {
      ["закрыт", "выполнен", "завершен", "сделан", "готов"].contains($0) ||
        ["закрыта", "закрыто", "закрыты", "готова", "готово", "готовы", "выполнен",
         "завершен", "сделан"].contains(where: $0.hasPrefix)
    }
  }
  var all: Bool {
    words.contains("все") && !open && !completed && !LocalQuestion.has(text, ["в работе", "в планах", "просроч"])
  }
  var title: String {
    if completed { return "Завершённые задачи" }
    if text.contains("просроч") { return "Просроченные задачи" }
    if text.contains("в работе") { return "В работе" }
    if text.contains("в планах") { return "В планах" }
    if all { return "Все задачи" }
    return "Открытые задачи"
  }
  var asksSource: Bool { question.refersToMeeting || question.refersToDocument }

  var mine: Bool {
    words.contains { ["мои", "моих", "моим", "моими"].contains($0) } ||
      LocalQuestion.has(text, ["на мне", "у меня", "для меня", "что мне "])
  }

  func asksAboutLastCard(in tasks: [Work]) -> Bool {
    guard asksParts, text.hasPrefix("а "), question.literal == nil, !asksSource, !mine,
          Self.codes(in: text).isEmpty, case .any = TaskDateFilter.parse(text, now: now),
          words.allSatisfy({ !["всем", "всех", "всеми", "задачах", "задачам", "задач"].contains($0) }),
          !LocalQuestion.has(text, ["проект", "исполнител", "просроч", "других", "остальных", " про ", " по теме "])
    else { return false }
    // Look for changes of scope, not an allow-list of verbs. “По ней”
    // remains a reference to the card regardless of the action requested.
    let people = Set(tasks.flatMap { LocalQuestion.words(LocalQuestion.normalize($0.who)) })
    return assigneeTerms(among: people).isEmpty
  }

  var asksTasks: Bool {
    if asksSource { return false }
    return asksParts || words.contains { $0.hasPrefix("задач") } ||
      LocalQuestion.has(text, ["открытые дела", "что осталось сделать", "что просроч"]) ||
      (question.literal == nil && TaskDateFilter.asksForPlan(text))
  }
  static func codes(in text: String) -> [String] {
    text.replacingOccurrences(of: "‑", with: "-").replacingOccurrences(of: "–", with: "-")
      .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" }).map(String.init).filter {
        let split = $0.split(separator: "-", omittingEmptySubsequences: false)
        // IDs are matched as strings. Even an oversized number is an
        // explicit restriction, never a request to use the attached card.
        return split.count == 2 && ["ml","t","т"].contains(split[0]) && !split[1].isEmpty &&
          split[1].allSatisfy { $0.isASCII && $0.isNumber }
      }.map { $0.replacingOccurrences(of: "т-", with: "t-") }
  }

  var asksParts: Bool { words.contains { $0.hasPrefix("подзадач") } }
  var pendingParts: Bool {
    open || LocalQuestion.has(text, ["осталось", "остались", "нужно сделать", "надо сделать", "не готов", "в работе"])
  }

  func parts(_ task: Work) -> [Work.Part] {
    if completed { return task.parts.filter(\.done) }
    if pendingParts { return task.parts.filter { !$0.done } }
    return task.parts
  }

  func detail(_ task: Work) -> String {
    guard asksParts || (!task.parts.isEmpty && LocalQuestion.has(text, ["осталось", "остались", "нужно сделать"])) else {
      return task.summary
    }
    let title = "**\(task.code)**  \(task.name)"
    guard !task.parts.isEmpty else { return title + "\n\nПодзадач нет." }
    let chosen = parts(task)
    guard !chosen.isEmpty else {
      return title + (completed ? "\n\nЗавершённых подзадач пока нет." : "\n\nВсе подзадачи выполнены.")
    }
    let label = completed ? "Готово" : pendingParts ? "Осталось сделать" : "Подзадачи"
    let rows = chosen.map { item in
      "- " + (completed || pendingParts ? "" : item.done ? "Готово · " : "Открыто · ") + item.name
    }
    return "\(title)\n\n\(label) · \(rows.count)\n\n" + rows.joined(separator: "\n")
  }

  static func personKey(_ word: String) -> String {
    for ending in ["овой", "евой", "иной", "ской", "ому", "ему", "ой", "ам", "ом", "а", "я", "у", "ю", "ы", "и", "е"] {
      guard word.hasSuffix(ending) else { continue }
      let width = ending.count == 4 ? 2 : ending.count
      if word.count - width >= 3 { return String(word.dropLast(width)) }
    }
    return word
  }

  /// Parse the subject up to the next task predicate or date expression.
  /// Unknown names stay constraints, independently of case and language.
  private static func endsAssignee(_ token: String) -> Bool {
    let words: Set<String> = [
      "на", "в", "во", "со", "за", "до", "от", "по", "для", "без", "или", "есть", "нет", "еще", "сейчас",
      "пока", "уже", "сегодня", "вчера", "завтра", "послезавтра", "не", "после", "раньше", "позже",
      "через", "из", "про", "что", "какие", "когда", "сколько", "все", "ко", "перед", "только", "срочно",
      "надо", "нужно", "необходимо", "можно", "следует", "должны", "будут", "были", "будет", "сделать"
    ]
    return token.count < 2 || !token.allSatisfy(\.isLetter) || words.contains(token) ||
      unfinished.contains(where: token.hasPrefix) ||
      ["открыт", "закрыт", "заверш", "готов", "выполн", "просроч", "задач", "подзадач", "запланир",
       "остал", "остает", "остают", "сделан", "законч", "срок", "дедлайн"]
        .contains(where: token.hasPrefix)
  }

  func assigneeTerms(among people: Set<String>) -> Set<String> {
    let normalized = Set(people.map(Self.personKey))
    var matching = Set(words.filter { $0.count >= 3 }.map(Self.personKey).filter { normalized.contains($0) })
    if let index = words.firstIndex(where: { $0 == "у" || $0 == "для" }), index + 1 < words.count {
      let name = words[index + 1]
      if !["меня", "нас", "кого", "команды", "всех", "проекта", "какого", "нее", "него", "этой", "этого"].contains(name),
         !normalized.contains(Self.personKey(name)) {
        // An unknown assignee must not expand the results to the entire team.
        return [Self.personKey(name)]
      }
      // Do not collapse "Анны Петровой" to "Анны" when the project
      // contains a different Anna. The surname may itself be unknown.
      if normalized.contains(Self.personKey(name)), index + 2 < words.count {
        let second = words[index + 2]
        if !Self.endsAssignee(second) {
          matching.insert(Self.personKey(second))
        }
      }
    }
    return matching
  }

  func matches(_ task: Work, assigneeKeys: Set<String>, topic: String?, date: TaskDateFilter,
               includeCompleted: Bool = false) -> Bool {
    if asksParts {
      guard !parts(task).isEmpty else { return false }
    } else if completed {
      guard task.stage == .done else { return false }
    } else {
      if !all && !includeCompleted && task.stage == .done { return false }
      if text.contains("в работе") && task.stage != .doing { return false }
      if text.contains("в планах") && task.stage != .planned { return false }
    }
    if mine && task.who != "Я" { return false }
    if text.contains("без исполнителя") && task.who != "Без исполнителя" { return false }
    if !assigneeKeys.isEmpty {
      let names = Set(LocalQuestion.words(LocalQuestion.normalize(task.who)).map(Self.personKey))
      if !assigneeKeys.isSubset(of: names) { return false }
    }
    if let topic, !LocalQuestion.normalize(task.contextText).contains(LocalQuestion.normalize(topic)) { return false }
    if text.contains("просроч") && !task.isOverdue(on: now) { return false }
    return date.accepts(task.due, now: now)
  }
}

extension Model {
  func taskOwner(_ link: Attachment) -> Model? {
    guard let owner = link.ownerID, owner != uid else { return self }
    return host?.projects.first { $0.uid == owner }
  }
  func taskResponse(_ turn: Turn, now: Date = Date()) -> LocalAnswer? {
    let query = turn.query
    if let draft = TaskDraft.command(query.text, now: now) {
      guard !draft.title.isEmpty else { return .init(text: "Укажи, что нужно сделать.") }
      let deadline = draft.due == TaskDeadline.none ? "" : " · \(draft.due)"
      return .init(text: "Черновик задачи\n\n**\(draft.title)**\(deadline)", proposedTask: draft)
    }
    let filter = TaskFilter(question: query, now: now)
    let group = !turn.selected && turn.scope == "Все проекты"
    var owners = group ? host?.projects.filter { !$0.demo } ?? [self] : [self]
    if turn.selected {
      guard turn.targets.allSatisfy({ $0.kind == .task || $0.kind == .tasks }) else { return nil }
      if turn.targets.allSatisfy({ $0.kind == .task }) {
        let attached: [(Model, Work)] = turn.targets.compactMap { link in
          guard let owner = taskOwner(link), let task = owner.work.first(where: { $0.id == link.taskID }) else { return nil }
          return (owner, task)
        }
        guard !attached.isEmpty else { return .init(text: "Выбранная задача больше не доступна.") }
        return .init(text: attached.map { filter.detail($0.1) }.joined(separator: "\n\n"),
                     sources: attached.map { routed(Attachment($0.1), in: $0.0) }.filter { !turn.files.contains($0) },
                     note: attached.count == turn.targets.count ? nil : "Часть задач больше не доступна.")
      }
      var ids = Set<UUID>()
      owners = turn.targets.compactMap(taskOwner).filter { ids.insert($0.uid).inserted }
      guard !owners.isEmpty else { return .init(text: "Выбранный проект больше не доступен.") }
    }
    if !turn.selected, turn.scope != "Только задачи", filter.asksSource { return nil }
    let codes = TaskFilter.codes(in: filter.text)
    guard !codes.isEmpty || turn.selected || turn.scope == "Только задачи" || filter.asksTasks else { return nil }
    let tasks = owners.flatMap { owner in owner.work.map { (owner, $0) } }
    if !codes.isEmpty {
      let named = tasks.filter { codes.contains($0.1.code.lowercased()) }
      guard !named.isEmpty else { return .init(text: "В выбранной области задач с таким номером нет.") }
      return .init(text: named.map { owner, task in
        (group ? "**\(owner.name)**\n\n" : "") + filter.detail(task)
      }.joined(separator: "\n\n"), sources: named.map { routed(Attachment($0.1), in: $0.0) })
    }
    let people = Set(tasks.flatMap {
      $0.1.who == "Без исполнителя" ? [] : LocalQuestion.words(LocalQuestion.normalize($0.1.who))
    })
    let keys = filter.assigneeTerms(among: people)
    let topic = query.literal ?? meetingTopic(query.text)
    let date = TaskDateFilter.parse(filter.text, now: now)
    if case .invalid = date {
      return .init(text: "Проверь дату и порядок границ периода. Можно написать «с 3 по 8 января» или «на 12.01.2027».")
    }
    let matching = tasks.filter { filter.matches($0.1, assigneeKeys: keys, topic: topic, date: date) }
    guard !matching.isEmpty else {
      if filter.asksParts { return .init(text: "По этим условиям подзадач нет.") }
      return .init(text: filter.title == "Открытые задачи" && tasks.allSatisfy({ $0.1.stage == .done })
        ? "Открытых задач нет." : "По этим условиям задач нет.")
    }
    let cap = query.short ? 5 : 20
    let rows = matching.prefix(cap).map { owner, t in
      let detail = query.short ? "" : " · \(t.who) · \(t.due.lowercased())"
      let project = group ? owner.name + " · " : ""
      if filter.asksParts { return project + filter.detail(t) }
      let status = filter.all ? " · " + t.stage.rawValue : ""
      return "- \(project)**\(t.code)**  \(t.name)" + status + detail
    }
    var shown = Set<UUID>()
    let sources: [Attachment]
    if matching.count == 1, let row = matching.first {
      var source = Attachment(row.1)
      source.name = row.1.code + " · " + source.name
      sources = [routed(source, in: row.0)]
    } else {
      sources = matching.map(\.0).filter { shown.insert($0.uid).inserted }.map { routed(Attachment(.tasks), in: $0) }
    }
    let heading = filter.asksParts ? "Задачи с подзадачами" : filter.title
    return .init(text: "### \(heading) · \(matching.count)\n\n" + rows.joined(separator: filter.asksParts ? "\n\n" : "\n"),
                 sources: sources, note: matching.count > cap ? "Показываю первые \(cap). Остальные доступны в списке задач." : nil)
  }
}
