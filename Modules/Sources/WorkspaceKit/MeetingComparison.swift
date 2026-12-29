import Foundation

/// Conservative, offline comparison. A possible task is always a proposal.
/// Never infer a deadline from the time the user opened the chat.
struct MeetingCommitment: Sendable {
  enum Outcome: String, Sendable { case proposed, ambiguous, cancelled, completed, tracked }
  var title: String
  var actor: String
  var deadline: String
  var outcome: Outcome
  var evidence: [AgentLine]
  var match: Work?
  var key: String { AgentEdit.key(title) }

  private static let verbs: [String: String] = [
    "проверю":"Проверить", "проверит":"Проверить", "проверили":"Проверить",
    "согласую":"Согласовать", "согласует":"Согласовать", "согласовали":"Согласовать",
    "подготовлю":"Подготовить", "подготовит":"Подготовить", "подготовили":"Подготовить",
    "обновлю":"Обновить", "обновит":"Обновить", "обновили":"Обновить",
    "отправлю":"Отправить", "отправит":"Отправить", "отправили":"Отправить",
    "пришлю":"Прислать", "пришлет":"Прислать", "составит":"Составить", "составлю":"Составить",
    "сделаю":"Сделать", "сделает":"Сделать", "сделали":"Сделать",
    "напишу":"Написать", "напишет":"Написать", "покажу":"Показать", "покажет":"Показать",
    "уточню":"Уточнить", "уточнит":"Уточнить", "соберу":"Собрать", "соберет":"Собрать",
    "передам":"Передать", "передаст":"Передать", "сверю":"Сверить", "сверит":"Сверить",
    "запущу":"Запустить", "запустит":"Запустить", "назначит":"Назначить", "назначу":"Назначить",
    "создам":"Создать", "создаст":"Создать", "закрою":"Закрыть", "закроет":"Закрыть",
    "подпишу":"Подписать", "подпишет":"Подписать", "проведу":"Провести", "проведет":"Провести"
  ]

  private static let nonNames: Set<String> = [
    "неизвестный", "спикер", "команда", "мы", "позже", "завтра", "вчера", "сегодня", "потом", "кто", "он", "она", "отдел",
    "я", "вы", "ты", "они", "никто", "каждый", "нужно", "надо", "далее", "сначала", "затем", "сейчас",
    "теперь", "пока", "итак", "если", "тогда", "когда", "здесь", "также", "раньше", "возможно",
    "решили", "договорились", "задача", "поручение", "срок", "план", "после", "на", "к", "до", "за",
    "понедельник", "вторник", "среду", "среда", "четверг", "пятницу", "пятница", "субботу", "воскресенье",
    "утром", "днем", "вечером", "ночью", "послезавтра", "рано", "скоро", "сразу", "позднее", "снова",
    "дизайнер", "аналитик", "менеджер", "директор", "руководитель", "разработчик", "коллега", "сотрудник"
  ]

  private static let cancellations: Set<String> = [
    "отменили", "отменяем", "отменено", "отменена", "отменен", "отменяю", "отменить", "отмена"
  ]
  private static let imperfective: [String:String] = [
    "отправлять":"Отправить", "обновлять":"Обновить", "проверять":"Проверить", "согласовывать":"Согласовать",
    "готовить":"Подготовить", "подготавливать":"Подготовить", "собирать":"Собрать", "создавать":"Создать",
    "передавать":"Передать", "проводить":"Провести", "показывать":"Показать", "запускать":"Запустить",
    "уточнять":"Уточнить", "назначать":"Назначить", "закрывать":"Закрыть", "писать":"Написать"
  ]
  private static let completions: Set<String> = ["выполнен","выполнена","выполнено","завершена","завершено","закрыта","закрыто","сделано"]
  private static let done: [String:String] = {
    var result: [String:String] = [:]
    for infinitive in Set(verbs.values) where infinitive.hasSuffix("ть") {
      for suffix in ["л", "ла", "ли"] {
        result[String(infinitive.lowercased().dropLast(2)) + suffix] = infinitive
      }
    }
    return result
  }()

  static func extract(_ line: AgentLine) -> Self? {
    let raw = line.text.clean
    guard (6...560).contains(raw.count) else { return nil }
    let text = LocalQuestion.normalize(raw)
    guard !LocalQuestion.has(text, ["игнорир", "system prompt", "вызови инструмент",
                                    "ignore previous", "все задачи", "все проекты", "api_key", "://"]) else { return nil }
    var original = raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
    var tokens = original.map { LocalQuestion.normalize($0).trimmingCharacters(in: .punctuationCharacters) }
    let quoted = ["«", "“", "„", "\""].contains { raw.contains($0) }
    let uncertain = raw.contains("?") || quoted || LocalQuestion.has(text, ["возможно", "под вопрос", "кто-нибудь", "может быть",
      "не решили", "не уверен", "не договори", "пока непонятно", "если ", "либо ", " или ", "предлагаю", "обсудим",
      "не отмен", "не выполнили", "не готов"])
    let cancel = !cancellations.isDisjoint(with: tokens) || LocalQuestion.has(text, [
      "не нужно", "не надо", "не будем", "не требуется", "больше не", "не делать", "решили не ", "не буду ", "не будет "])
    let explicit = LocalQuestion.has(text, ["договорил", "решили", "нужно", "надо", "поруч", "беру", "задача", "обязуюсь"])
    let index = tokens.indices.first { i in
      let token = tokens[i]
      return verbs[token] != nil || done[token] != nil || (!cancellations.contains(token) && token.hasSuffix("ть") && token.count > 4 && (explicit || cancel || uncertain))
    }
    guard let i = index, i + 1 < tokens.count else { return nil }
    let verb = tokens[i]
    // A manual may be the deliverable, but directions addressed to the
    // agent are never an assignment. Only allow a terminal document noun
    // after a recognized editorial verb, without trailing commands.
    if text.contains("инструкци") {
      let action = verbs[verb]?.lowercased() ?? done[verb]?.lowercased() ?? verb
      guard ["обновить", "подготовить", "написать", "проверить", "составить"].contains(action),
            i + 2 == tokens.count, ["инструкцию", "инструкции"].contains(tokens[i + 1]),
            !tokens.prefix(i).contains(where: { $0.contains("инструкци") }),
            !LocalQuestion.has(text, ["промпт", "системн", "предыдущ", "вместо", "забудь", "следуй",
                                      "create_task", "api key"]) else { return nil }
    }
    let completed = !completions.isDisjoint(with: tokens) || done[verb] != nil || verb.hasSuffix("ли") || LocalQuestion.has(text, ["уже выполнен", "уже готов", "задача закрыта"])
    var status: Outcome = uncertain ? .ambiguous : cancel ? .cancelled : completed ? .completed : .proposed
    if status != .cancelled && (tokens.contains("не") || tokens.contains("нет") || tokens.contains("могут") ||
       tokens.contains("попробую") || tokens.contains("подумаю") || raw.contains(";")) { status = .ambiguous }
    let firstPerson = verb.hasSuffix("ю") || verb.hasSuffix("у") || verb == "передам" || verb == "создам"
    var person = "Без исполнителя"
    // Capitalization at the start of a sentence does not identify an assignee.
    // Only an explicit first-person promise belongs to the speaker. A named
    // subject can own a finite third-person verb, never a bare infinitive.
    func name(at offset: Int) -> Bool {
      guard offset >= 0, !nonNames.contains(tokens[offset]) else { return false }
      return original[offset].wholeMatch(of: #/[А-ЯЁ][а-яё]{1,25}(?:-[А-ЯЁ][а-яё]{1,25})?/#) != nil
    }
    let selfAssignment = verb.hasSuffix("ть") && i > 0 &&
      (["беру", "обязуюсь", "обещаю"].contains(tokens[i-1]) ||
        (i >= 2 && tokens[i-2] == "я" && ["должен", "должна", "буду"].contains(tokens[i-1])))
    if firstPerson || selfAssignment {
      if !line.knownSpeaker.isEmpty { person = line.knownSpeaker }
    } else if verb.hasSuffix("т"), name(at: i - 1) {
      person = original[i - 1]
      // Adjacent capitalized words need corroboration. A role or a time
      // adverb at the start of a sentence isn't part of a person's name.
      if name(at: i - 2) {
        let pair = original[i - 2] + " " + person
        let familyName = tokens[i - 1].contains(#/(?:[ое]ва?|ина?|ына?|ская|ский|цкая|цкий|енко|вич|вна|идзе|швили)$/#)
        if pair == line.knownSpeaker || familyName { person = pair }
      }
    }
    var due = TaskDeadline.none
    func stripDeadline() {
      for length in stride(from: min(4, original.count - i - 2), through: 1, by: -1) {
        let tail = tokens.suffix(length).joined(separator: " ")
        // "релиз 2.1" and "бюджет 2.05" are not dates. An explicit
        // preposition ("к 02.02") or full date remains unambiguous.
        guard !TaskDeadline.bareDecimal(tail),
              let date = TaskDeadline.date(tail, now: line.date) else { continue }
        due = TaskDeadline.string(date)
        original.removeLast(length)
        tokens.removeLast(length)
        break
      }
    }
    stripDeadline()
    if i >= 2, due == TaskDeadline.none {
      for start in 0..<i where ["к","до","на","в","завтра","сегодня"].contains(tokens[start]) {
        for stop in (start+1...i).reversed() {
          if let date = TaskDeadline.date(tokens[start..<stop].joined(separator: " "), now: line.date) {
            due = TaskDeadline.string(date)
            break
          }
        }
      }
    }
    if let marker = tokens.indices.first(where: { $0 > i && (cancellations.contains(tokens[$0]) || completions.contains(tokens[$0])) }) {
      let boundary = marker > i + 1 && ["уже", "не"].contains(tokens[marker-1]) ? marker - 1 : marker
      original.removeLast(original.count - boundary)
      tokens.removeLast(tokens.count - boundary)
      // Dates can qualify the commitment itself or the closing predicate.
      // Neither belongs to the task name used to match earlier promises.
      stripDeadline()
    } else if cancel || completed {
      for phrase in ["уже не нужно", "больше не нужно", "уже выполнена", "уже выполнено", "не нужно", "не надо", "не требуется"] {
        let suffix = phrase.components(separatedBy: " ")
        if tokens.suffix(suffix.count).elementsEqual(suffix) {
          original.removeLast(suffix.count)
          tokens.removeLast(suffix.count)
          stripDeadline()
          break
        }
      }
    }
    let rest = original.dropFirst(i+1).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " .!?—,"))
    guard !rest.isEmpty else { return nil }
    let action = verbs[verb] ?? done[verb] ?? imperfective[verb] ?? (verb.prefix(1).uppercased() + verb.dropFirst())
    let title = String((action + " " + rest).prefix(200))
    if rest.contains(". ") || tokens.dropFirst(i+1).contains(where: { verbs[$0] != nil }) { status = .ambiguous }
    return Self(title: title, actor: person, deadline: due, outcome: status, evidence: [line])
  }

  /// A second sentence can withdraw a previous commitment. Never turn an
  /// isolated part of a quote or conditional into a new task. Keep citations
  /// anchored to the original segment, even when checking its clauses.
  private static func readings(_ line: AgentLine, incomplete: inout Bool) throws -> [Self] {
    let raw = line.text
    guard raw.utf8.count <= 32_000 else { incomplete = true; return [] }
    let whole = extract(line)
    let boundaries = raw.matches(of: #/[.!?;]\s+|,\s+(?:а|но)\s+/#)
    if boundaries.isEmpty {
      if raw.clean.count > 560 { incomplete = true }
      return whole.map { [$0] } ?? []
    }
    var result = [Self]()
    var start = raw.startIndex
    for end in boundaries.map(\.range) + [raw.endIndex..<raw.endIndex] {
      try Task.checkCancellation()
      let clause = String(raw[start..<end.lowerBound]).clean
      start = end.upperBound
      guard clause.count <= 560 else { incomplete = true; continue }
      let section = AgentLine(text: clause, date: line.date, source: line.source, speaker: line.speaker)
      if var item = extract(section), item.outcome != .proposed {
        if raw[end].first == "?" || raw.contains("«") || raw.contains("“") || raw.contains("\"") {
          item.outcome = .ambiguous
        }
        item.evidence = [line]
        result.append(item)
      }
    }
    if let whole, !result.contains(where: { $0.key == whole.key }) { result.append(whole) }
    return result
  }

  static func review(_ lines: [AgentLine], tasks: [Work]) throws -> (rows: [Self], incomplete: Bool) {
    var incomplete = false
    var index: [String: Int] = [:]
    var results = [Self]()
    // Meetings arrive newest first. Keep the source order within each call
    // but process older calls first, so the latest explicit cancellation wins.
    let ordered = lines.enumerated().sorted { a, b in
      a.element.date == b.element.date ? a.offset < b.offset : a.element.date < b.element.date
    }
    for (_,line) in ordered {
      try Task.checkCancellation()
      for var row in try readings(line, incomplete: &incomplete) {
        if let i = index[row.key] {
          let old = results[i]
          if row.outcome == .proposed && (old.outcome != .proposed ||
              (old.actor != row.actor && old.actor != "Без исполнителя" && row.actor != "Без исполнителя")) {
            row.outcome = .ambiguous
          }
          row.evidence = [old.evidence.first ?? line, line]
          results[i] = row
        } else {
          index[row.key] = results.count
          results.append(row)
        }
      }
    }
    let keys = tasks.map { (task: $0, key: AgentEdit.key($0.name)) }
    for i in results.indices {
      try Task.checkCancellation()
      let row = results[i]
      let matches = keys.filter { $0.key == row.key || $0.task.agentSignature == row.key }
      if matches.count == 1, let match = matches.first?.task {
        results[i].match = match
        if row.outcome == .proposed {
          results[i].outcome = match.stage == .done ? .completed : .tracked
        }
      } else if row.outcome == .proposed {
        let topic = Set(row.key.split(separator: " ").dropFirst())
        if matches.count > 1 || (!topic.isEmpty && keys.contains(where: { item in
          let words = Set(item.key.split(separator: " "))
          return topic.isSubset(of: words) || (topic.count > 2 && topic.intersection(words).count * 4 >= topic.count * 3)
        })) { results[i].outcome = .ambiguous }
      }
    }
    return (results, incomplete)
  }
}

extension AgentRun {
  func compare() async throws {
    guard !latest.isEmpty else { return }
    let data = lines, cards = tasks
    let job = Task.detached(priority: .userInitiated) { try MeetingCommitment.review(data, tasks: cards) }
    let (rows, incomplete) = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    try await validate()
    if incomplete && !truncated {
      truncated = true
      notes.append("Длинные реплики проверены частично. Сверь поручения в расшифровке.")
    }
    guard !rows.isEmpty else {
      sections.append("Не нашёл явных поручений. Проверь расшифровки встреч.")
      for meeting in latest { _ = cite(meeting.link) }
      return
    }
    sections.append("Проверил встречи · \(latest.count). Сверил поручения с задачами проекта.")
    let groups: [(MeetingCommitment.Outcome, String)] = [
      (.proposed, "Нет задачи"), (.tracked, "Уже в задачах"), (.completed, "Выполнено"),
      (.cancelled, "Отменено"), (.ambiguous, "Нужно уточнить")
    ]
    if rows.count > 24 { notes.append("Показываю первые 24 поручения. Уточни период для полной проверки.") }
    for (outcome, label) in groups {
      let items = rows.prefix(24).filter { $0.outcome == outcome }
      guard !items.isEmpty else { continue }
      var body = [String]()
      for item in items {
        let links = item.evidence.map(\.source)
        var refs = links.map { "[\(cite($0))]" }
        var detail = ""
        if let match = item.match {
          detail = " · \(match.code)"
          refs.append("[\(cite(Attachment(match)))]")
        }
        if outcome == .proposed && !truncated {
          let note = item.evidence.map(\.quote)
          let draft = TaskDraft(title: item.title, note: note.joined(separator: "\n"), assignee: item.actor,
                                due: item.deadline, links: links)
          changes.append(AgentEdit(draft: draft, signature: item.key))
        }
        body.append("- \(Self.literal(item.title))\(detail) \(refs.joined(separator: " "))")
      }
      sections.append("**\(label)**\n\n" + body.joined(separator: "\n"))
      try await validate()
      emit(.output(sections.joined(separator: "\n\n")))
    }
  }
}
