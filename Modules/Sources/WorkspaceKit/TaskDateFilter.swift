import Foundation

/// Interpret the requested local days once per question. A malformed date
/// must not broaden the answer to every open task in the project.
enum TaskDateFilter {
  case any, missing, invalid
  case days(from: Date?, through: Date?)

  func accepts(_ value: String, now: Date) -> Bool {
    switch self {
    case .any: return true
    case .missing: return value == TaskDeadline.none
    case .invalid: return false
    case .days(let from, let end):
      guard let day = TaskDeadline.date(value, now: now) else { return false }
      if let from, day < from { return false }
      if let end, day > end { return false }
      return true
    }
  }

  // All tokens are fixed. Keep date boundaries so "на 12.04.2027 в работе"
  // is independent of the order of filters and "на 31.04" stays invalid.
  private static let month = TaskDeadline.months.joined(separator: "|")
  private static let weekday = TaskDeadline.weekdays.flatMap { $0 }.joined(separator: "|")
  private static let numeric = #"\d{1,2}\.\d{1,2}(?:\.\d{2,4})?"#
  private static let day = [
    numeric, #"\d{1,2} (?:\#(month))(?: \d{2,4})?"#,
    "сегодня", "завтра", "послезавтра", "вчера",
    #"(?:(?:следующ\p{L}*|прошл\p{L}*|предыдущ\p{L}*|этот|эту|это|этой|этого|этому) )?(?:\#(weekday))"#,
    #"через (?:неделю|две недели|день|\d+ (?:день|дня|дней|неделю|недели|недель))"#
  ].joined(separator: "|")
  private static let names = "январь февраль март апрель май июнь июль август сентябрь октябрь ноябрь декабрь"
    .split(separator: " ").map(String.init)
  private static let monthPattern = try! NSRegularExpression(
    pattern: #"\b(?:на|за) (\#(names.joined(separator: "|")))(?: (\d{4}))?\b"#)
  private static let relativeMonth = try! NSRegularExpression(
    pattern: #"\b(следующ\p{L}*|прошл\p{L}*|предыдущ\p{L}*|текущ\p{L}*|этот|этом) (?:месяц|месяце)\b"#)
  private static let nextDays = try! NSRegularExpression(
    pattern: #"\b(?:ближайш\p{L}*|следующ\p{L}*) (\d+) (?:день|дня|дней)\b"#)
  private static let rangePattern = try! NSRegularExpression(
    pattern: #"\b(?:с|со|от) (\#(day)|\d{1,2}) (?:по|до) (\#(day))\b"#)
  private static let dayPattern = try! NSRegularExpression(
    pattern: #"\b(?:(до|к|ко|по|на|в|во|после|с|со|от|раньше|позже|не позднее) )?(\#(day))\b"#)
  private static let weekPattern = try! NSRegularExpression(
    pattern: #"\b(?:(до конца|к концу|на|за|в) )?(?:(следующ\p{L}*|прошл\p{L}*|предыдущ\p{L}*|текущ\p{L}*|этой|эту) )?(неделе|неделю|недели|выходных|выходные)\b"#)

  private static func fields(_ expression: NSRegularExpression, in text: String) -> (String, String)? {
    guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let detail = Range(match.range(at: 2), in: text) else { return nil }
    let prefix = Range(match.range(at: 1), in: text).map { String(text[$0]) } ?? ""
    return (prefix, String(text[detail]))
  }

  // A standalone planning question may omit "задачи". Consume the whole
  // phrase: a date mentioned in a question about a price, meeting or document
  // is not enough to switch the conversation to tasks.
  private static let agenda = try! NSRegularExpression(pattern:
    #"^(?:(?:а|и) )?(?:что|какие планы)(?: у (?:меня|нас|[\p{L}-]{2,}(?: [\p{L}-]{2,})?)| мне)?(?: (?:запланировано|в работе|в планах|(?:нужно|надо|осталось) (?:сделать|закрыть|завершить)))?(?: (?:на|до|к|в|за))?$"#)

  private static func normalizedPeriod(_ prompt: String) -> String {
    TaskDeadline.localDates(in: prompt).trimmingCharacters(in: .punctuationCharacters)
      .replacingOccurrences(of: "завтрашнему дню", with: "завтра")
      .replacingOccurrences(of: "завтрашнего дня", with: "завтра")
      .replacingOccurrences(of: "сегодняшнего дня", with: "сегодня")
  }

  private static func removingPeriod(_ text: String) -> String? {
    let full = NSRange(text.startIndex..., in: text)
    for pattern in [rangePattern, relativeMonth, nextDays, monthPattern, dayPattern, weekPattern] {
      guard let match = pattern.firstMatch(in: text, range: full),
            let span = Range(match.range, in: text) else { continue }
      let prefix = String(text[..<span.lowerBound]).replacingOccurrences(
        of: #"(?:^| )(на|в|за|к|до) $"#, with: "", options: .regularExpression)
      return LocalQuestion.normalize(prefix + " " + text[span.upperBound...])
    }
    return nil
  }

  static func asksForPlan(_ prompt: String) -> Bool {
    let text = normalizedPeriod(prompt)
    let rest = removingPeriod(text)
    guard let value = rest ?? (text.hasSuffix("в работе") || text.hasSuffix("в планах") ||
      text.hasSuffix("запланировано") ? text : nil) else { return false }
    return agenda.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
  }

  // "А на пятницу?" replaces only the date of the previous local list.
  // No document content or conversation text is forwarded to a provider.
  static func refinement(_ prompt: String, in thread: Conversation, scope: String) -> String? {
    let period = normalizedPeriod(prompt)
    guard period.hasPrefix("а "), removingPeriod(period) == "а" else { return nil }
    for previous in thread.messages.suffix(6).reversed() {
      guard previous.mode == .local, previous.status == nil, previous.responseScope == scope,
            previous.files.isEmpty, previous.proposedTask == nil,
            previous.selectedSources?.isEmpty != false,
            previous.citations.allSatisfy({ $0.kind == .tasks || $0.kind == .task }) else { return nil }
      let q = LocalQuestion(previous.question)
      let text = normalizedPeriod(q.normalized)
      let stem = removingPeriod(text) ?? text
      // Empty task lists legitimately have no citations. Only follow a
      // prior local list intent, never an attachment or a proposed action.
      if stem == "а" { continue }
      guard q.literal == nil, TaskFilter.codes(in: text).isEmpty,
            !LocalQuestion.has(text, ["без срока", "без даты", "без дедлайна", "просроч"]),
            TaskFilter(question: q, now: Date()).asksTasks else { return nil }
      return stem + " " + period.dropFirst(2)
    }
    return nil
  }

  static func parse(_ prompt: String, now: Date) -> Self {
    if LocalQuestion.has(prompt, ["без срока", "без дедлайна", "без даты"]) { return .missing }
    let text = normalizedPeriod(prompt)
    let cal = TaskDeadline.calendar
    func plus(_ days: Int, to date: Date) -> Date? { cal.date(byAdding: .day, value: days, to: date) }
    let full = NSRange(text.startIndex..., in: text)
    let today = cal.startOfDay(for: now)
    func monthOf(_ first: Date) -> Self {
      guard let interval = cal.dateInterval(of: .month, for: first), let end = plus(-1, to: interval.end) else { return .invalid }
      return .days(from: interval.start, through: end)
    }
    if let span = nextDays.firstMatch(in: text, range: full), let digits = Range(span.range(at: 1), in: text) {
      guard let count = Int(text[digits]), (1...3660).contains(count) else { return .invalid }
      return .days(from: today, through: plus(count - 1, to: today))
    }
    if let (left, right) = fields(rangePattern, in: text) {
      // In "с 3 по 8 января" the second boundary supplies the month.
      let first = left.allSatisfy(\.isNumber) ? left + String(right.drop(while: \.isNumber)) : left
      guard let start = TaskDeadline.date(first, now: now),
            let end = TaskDeadline.date(right, now: now), start <= end else { return .invalid }
      return .days(from: start, through: end)
    }
    if let (prefix, spec) = fields(dayPattern, in: text) {
      guard let day = TaskDeadline.date(spec, now: now) else { return .invalid }
      switch prefix {
      case "до", "к", "ко", "по", "не позднее": return .days(from: nil, through: day)
      case "после", "позже": return .days(from: plus(1, to: day), through: nil)
      case "раньше": return .days(from: nil, through: plus(-1, to: day))
      case "с", "со", "от": return .days(from: day, through: nil)
      default: return .days(from: day, through: day)
      }
    }
    if let match = weekPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
       let range = Range(match.range, in: text) {
      let spec = String(text[range])
      let delta = spec.contains("следующ") ? 7 : LocalQuestion.has(spec, ["прошл", "предыдущ"]) ? -7 : 0
      guard let monday = cal.dateInterval(of: .weekOfYear, for: now)?.start,
            let start = plus(delta + (spec.contains("выходн") ? 5 : 0), to: monday),
            let end = plus(delta + 6, to: monday) else { return .invalid }
      return .days(from: spec.contains("конц") ? nil : start, through: end)
    }
    if let match = relativeMonth.firstMatch(in: text, range: full),
       let range = Range(match.range(at: 1), in: text) {
      let prefix = text[range]
      let delta = prefix.hasPrefix("следующ") ? 1 : prefix.hasPrefix("прошл") || prefix.hasPrefix("предыдущ") ? -1 : 0
      guard let day = cal.date(byAdding: .month, value: delta, to: today) else { return .invalid }
      return monthOf(day)
    }
    if let match = monthPattern.firstMatch(in: text, range: full), let range = Range(match.range(at: 1), in: text),
       let index = names.firstIndex(of: String(text[range])) {
      let month = index + 1
      let explicit = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) }
      let year = explicit ?? cal.component(.year, from: today) + (month < cal.component(.month, from: today) ? 1 : 0)
      guard (1000...9999).contains(year), let day = cal.date(from: DateComponents(year: year, month: month, day: 1))
      else { return .invalid }
      return monthOf(day)
    }
    return .any
  }
}
