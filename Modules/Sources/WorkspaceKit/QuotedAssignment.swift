import Foundation

extension TaskDraft {
  /// A suggestion is stored with the draft. In particular, a relative
  /// deadline must not move when the application is reopened tomorrow.
  struct FieldOffer: Codable, Equatable {
    let person: String
    let due: String
    let relative: Bool
  }

  mutating func apply(_ fields: FieldOffer) {
    guard fields == offer else { return }
    assignee = fields.person
    due = fields.due
    offer = nil
  }

  /// Only a single quoted statement, one future action, and one explicit
  /// deadline at either edge. Uncertain wording keeps the original draft.
  /// This never assigns or schedules anything on its own.
  static func quotedAssignment(_ markdown: String, now: Date) -> TaskDraft? {
    guard markdown.hasPrefix("> "), markdown.utf8.prefix(513).count < 513 else { return nil }
    let sentence = String(markdown.dropFirst(2)).clean
    let text = sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence
    guard text.range(of: #"^[\p{L}\d -]{5,136}$"#, options: .regularExpression) != nil else { return nil }
    var words = text.split(separator: " ").map(String.init)
    guard words.count >= 4, !words.contains(where: { ambiguousWords.contains($0.lowercased()) }) else { return nil }
    // Do not consume an extra actor or noun to make a plausible date.
    func edge(prefix: Bool) -> (length: Int, date: Date, relative: Bool)? {
      for length in (1...min(4, words.count - 3)).reversed() {
        let tokens = prefix ? words.prefix(length) : words.suffix(length)
        let spec = tokens.joined(separator: " ")
        if let date = TaskDeadline.date(spec, now: now) {
          let absolute = tokens.last.map { ($0.count == 4 && Int($0) != nil) || $0.range(
            of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil } ?? false
          return (length, date, !absolute)
        }
      }
      return nil
    }
    let first = edge(prefix: true)
    let last = edge(prefix: false)
    guard let time = first ?? last, first == nil || last == nil else { return nil }
    if first != nil { words.removeFirst(time.length) } else { words.removeLast(time.length) }
    let verbs = words.indices.filter { actions[words[$0]] != nil }
    guard verbs.count == 1, let verb = verbs.first, (1...2).contains(verb), verb + 1 < words.count,
          let action = actions[words[verb]] else { return nil }
    let names = words.prefix(verb)
    guard names.allSatisfy({ !nonNameWords.contains($0.lowercased()) &&
      $0.range(of: #"^[А-ЯЁ][а-яё]{1,24}(?:-[А-ЯЁ][а-яё]{1,22})?$"#,
               options: .regularExpression) != nil }) else { return nil }
    let object = words.dropFirst(verb + 1)
    // A second possible deadline inside the object cannot be separated safely.
    guard !object.contains(where: { TaskDeadline.date(String($0), now: now) != nil }) else { return nil }
    let title = ([action] + object).joined(separator: " ")
    let offer = FieldOffer(person: names.joined(separator: " "), due: TaskDeadline.string(time.date),
                           relative: time.relative)
    return TaskDraft(title: title, note: sentence, assignee: "Без исполнителя", offer: offer)
  }

  // Common introductory words, roles and organisations also start with
  // capitals. Reject the suggestion, rather than trimming a possible name.
  private static let nonNameWords: Set<String> = [
    "сначала", "затем", "потом", "после", "тогда", "ещё", "еще", "сейчас", "позже", "также", "далее",
    "теперь", "ранее", "скоро", "только", "лично", "вместо", "наконец", "отдельно", "здесь", "там",
    "наш", "наша", "ваш", "ваша", "директор", "руководитель", "инженер", "менеджер", "дизайнер",
    "аналитик", "куратор", "координатор", "юрист", "ответственный", "ответственная", "исполнитель",
    "сотрудник", "подрядчик", "курьер", "склад", "офис", "проект", "компания", "поставщик", "партнёр",
    "партнер", "заказчик", "клиент", "банк", "группа", "поддержка", "бухгалтерия", "программа"
  ]
  private static let ambiguousWords: Set<String> = [
    "он", "она", "они", "это", "кто", "мы", "команда", "система", "сервис", "агент", "бот", "отдел",
    "если", "может", "возможно", "не", "или", "и", "либо", "ли", "вроде", "когда", "но", "пока"
  ]
  private static let actions = [
    "проверит": "Проверить", "подготовит": "Подготовить", "отвезет": "Отвезти", "отвезёт": "Отвезти",
    "отправит": "Отправить", "обновит": "Обновить", "сверит": "Сверить", "согласует": "Согласовать",
    "уточнит": "Уточнить", "соберет": "Собрать", "соберёт": "Собрать", "передаст": "Передать",
    "покажет": "Показать", "доставит": "Доставить", "напишет": "Написать", "подпишет": "Подписать"
  ]
}
