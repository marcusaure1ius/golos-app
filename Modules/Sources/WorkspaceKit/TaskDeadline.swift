import Foundation

/// Task deadlines are local civil days. Resolve relative input at entry time,
/// never when opening a previously saved task.
enum TaskDeadline {
  static let none = "Без срока"
  static let shortcuts = ["Сегодня", "Завтра", "В пятницу", "Через неделю", none]
  static var calendar: Calendar {
    var value = Calendar(identifier: .gregorian)
    value.locale = Locale(identifier: "ru_RU")
    value.firstWeekday = 2
    return value
  }
  private static let formatter: DateFormatter = {
    let format = DateFormatter()
    format.calendar = calendar
    format.locale = Locale(identifier: "ru_RU")
    format.dateFormat = "d MMMM yyyy"
    format.isLenient = false
    format.timeZone = .autoupdatingCurrent
    return format
  }()
  static func string(_ date: Date) -> String { formatter.string(from: date) }

  static let weekdays = [
    ["воскресенье", "воскресенья", "воскресенью"],
    ["понедельник", "понедельника", "понедельнику"],
    ["вторник", "вторника", "вторнику"],
    ["среду", "среды", "среде"],
    ["четверг", "четверга", "четвергу"],
    ["пятницу", "пятницы", "пятнице"],
    ["субботу", "субботы", "субботе"],
  ]
  static let months = "января февраля марта апреля мая июня июля августа сентября октября ноября декабря"
    .split(separator: " ").map(String.init)

  static func localDates(in text: String) -> String {
    text.replacingOccurrences(of: #"\b(\d{4})-(\d{2})-(\d{2})\b"#, with: "$3.$2.$1", options: .regularExpression)
  }

  static func bareDecimal(_ value: String) -> Bool {
    value.wholeMatch(of: #/\d{1,2}\.\d{1,2}/#) != nil
  }

  static func date(_ input: String, now: Date = Date()) -> Date? {
    let normalized = localDates(in: LocalQuestion.normalize(input))
    if normalized.isEmpty || normalized == "без срока" { return nil }
    let cal = calendar
    let today = cal.startOfDay(for: now)
    func plus(_ n: Int) -> Date? { cal.date(byAdding: .day, value: n, to: today) }
    let value = normalized.replacingOccurrences(of: #"^(на|в|во|до|к|ко|по)\s+"#, with: "", options: .regularExpression)
    switch value {
    case "вчера": return plus(-1)
    case "сегодня": return today
    case "завтра": return plus(1)
    case "послезавтра": return plus(2)
    case "через неделю": return plus(7)
    case "через две недели": return plus(14)
    case "через день": return plus(1)
    default: break
    }
    if let i = weekdays.firstIndex(where: { $0.contains(value) }) {
      return plus((i + 1 - cal.component(.weekday, from: today) + 7) % 7)
    }
    let tokens = value.split(whereSeparator: { $0 == " " || $0 == "." }).map(String.init)
    // Parse modified weekdays as a day, so ranges and "до"/"после"
    // use the same boundary rules as numeric dates.
    if tokens.count == 2, let i = weekdays.firstIndex(where: { $0.contains(tokens[1]) }),
       let monday = cal.dateInterval(of: .weekOfYear, for: today)?.start {
      let prefix = tokens[0]
      let offset: Int
      if prefix.hasPrefix("следующ") { offset = 7 }
      else if ["этот", "эту", "это", "этой", "этого", "этому"].contains(prefix) { offset = 0 }
      else if prefix.hasPrefix("прошл") || prefix.hasPrefix("предыдущ") { offset = -7 }
      else { return nil }
      return cal.date(byAdding: .day, value: (i + 6) % 7 + offset, to: monday)
    }
    if tokens.count == 3, tokens[0] == "через", ["день", "дня", "дней"].contains(tokens[2]),
       let days = Int(tokens[1]), (1...3660).contains(days) {
      return plus(days)
    }
    if tokens.count == 3, tokens[0] == "через", ["неделю", "недели", "недель"].contains(tokens[2]),
       let weeks = Int(tokens[1]), (1...520).contains(weeks) {
      return plus(weeks * 7)
    }
    guard (2...3).contains(tokens.count), let day = Int(tokens[0]), (1...31).contains(day),
          let month = (months.firstIndex(of: tokens[1]).map { $0 + 1 } ?? Int(tokens[1])),
          (1...12).contains(month) else { return nil }
    let year = cal.component(.year, from: today)
    let candidates: [Int]
    if tokens.count == 3 {
      guard tokens[2].count == 4, let y = Int(tokens[2]), (1000...9999).contains(y) else { return nil }
      candidates = [y]
    } else {
      candidates = Array(year...year+8) // includes the next leap day
    }
    for y in candidates {
      guard let d = cal.date(from: DateComponents(year: y, month: month, day: day)),
            cal.component(.day, from: d) == day else { continue }
      if tokens.count == 3 || d >= today { return d }
    }
    return nil
  }

  static func freeze(_ value: String, now: Date = Date()) -> String {
    guard shortcuts.contains(value), let date = date(value, now: now) else { return value }
    return string(date)
  }
  static func label(_ value: String, now: Date = Date()) -> String {
    guard let d = date(value, now: now) else { return value }
    let cal = calendar
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: d).day
    if days == 0 { return "Сегодня" }
    if days == 1 { return "Завтра" }
    return cal.isDate(now, equalTo: d, toGranularity: .year) ?
      string(d).split(separator: " ").prefix(2).joined(separator: " ") : string(d)
  }
}

extension Work {
  func isOverdue(on now: Date) -> Bool {
    guard stage != .done, let end = TaskDeadline.date(due, now: now) else { return false }
    return end < TaskDeadline.calendar.startOfDay(for: now)
  }
}
