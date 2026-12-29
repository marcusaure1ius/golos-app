import Foundation

enum AutomationKind: String, CaseIterable, Codable, Sendable {
  case meeting, daily
  var title: String { self == .meeting ? "После встречи" : "Ежедневный обзор" }
  var icon: String { self == .meeting ? "waveform" : "calendar" }
  var steps: [String] {
    [self == .meeting ? "Проверить новую расшифровку" : "Проверить доступ к проекту",
     self == .meeting ? "Сверить поручения с задачами и документами" : "Посчитать открытые задачи, сроки и расхождения",
     "Показать результат во «Входящих»"]
  }
}

struct AutomationRule: Equatable, Codable, Sendable {
  enum Mode: String, Codable, Sendable {
    case active, paused
    var label: String { self == .active ? "Включено" : "На паузе" }
  }
  let kind: AutomationKind
  var version = UUID()
  var mode = Mode.active
  var hour: Int
  var seen = Set<String>()
  var start: Date

  func dayID(_ date: Date, calendar: Calendar) -> String {
    let day = calendar.dateComponents([.year, .month, .day], from: date)
    return "\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)"
  }

  func scheduled(_ date: Date, calendar: Calendar) -> String? {
    guard date >= start, let time = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: date),
          calendar.isDate(date, inSameDayAs: time), time <= date, time >= start else { return nil }
    return ProjectInsight.hash(["daily", dayID(date, calendar: calendar)])
  }
}

/// No titles, text, URLs, user-provided IDs or thrown error descriptions
/// in this journal. Only opaque digests, typed states, counts and timestamps.
struct AutomationReport: Codable, Equatable, Sendable {
  let open: Int
  let done: Int
  let overdue: Int
  let limited: Bool
  // Only opaque IDs cross a restart. An inbox decision can change after
  // compare, including while an earlier delivery is being retried.
  struct Candidate: Equatable, Codable, Sendable {
    let key: String
    let choice: String
    let conflict: Bool
  }
  private(set) var candidates: [Candidate]
  // The first preview recorded totals and approval hashes, without the
  // per-insight keys. Keep that history intact. Never guess an ID from the
  // order of the choices or allow an incomplete comparison to send it.
  private struct Previous: Codable, Equatable, Sendable {
    let choices: [String]
    let missing: Int
    let conflicts: Int
  }
  private var previous: Previous?
  var needsComparison: Bool { previous != nil }
  var missing: Int { previous?.missing ?? (candidates.count - conflicts) }
  var conflicts: Int { previous?.conflicts ?? candidates.filter(\.conflict).count }
  var choices: [String] { previous?.choices ?? candidates.map(\.choice) }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    open = try fields.decode(Int.self, forKey: .open)
    done = try fields.decode(Int.self, forKey: .done)
    overdue = try fields.decode(Int.self, forKey: .overdue)
    limited = try fields.decode(Bool.self, forKey: .limited)
    if fields.contains(.candidates) {
      candidates = try fields.decode([Candidate].self, forKey: .candidates)
      previous = try fields.decodeIfPresent(Previous.self, forKey: .previous)
    } else {
      candidates = []
      previous = try Previous(from: decoder)
    }
    if let previous {
      guard candidates.isEmpty, previous.conflicts >= 0,
            previous.conflicts <= previous.choices.count,
            previous.missing == previous.choices.count - previous.conflicts else {
        throw DecodingError.dataCorruptedError(forKey: .previous, in: fields, debugDescription: "Invalid report totals")
      }
    }
  }

  mutating func omit(_ hidden: (String) -> Bool) {
    candidates.removeAll { hidden($0.key) }
  }

  init(_ scan: InsightScan, for event: String? = nil, skipping: Set<String> = []) {
    let tasks = scan.inputs.cards
    let pending = tasks.filter { $0.stage != .done }
    open = pending.count
    done = tasks.count - open
    overdue = pending.filter { $0.isOverdue(on: TaskDeadline.calendar.startOfDay(for: scan.checkedAt)) }.count
    let rows = scan.rows.filter { row in
      if skipping.contains(row.approvalID) { return false }
      guard let event else { return true }
      return row.links.contains { $0.meetingToken == event }
    }
    limited = scan.limited
    candidates = rows.map { Candidate(key: $0.id, choice: $0.approvalID, conflict: $0.kind == .conflict) }
  }

  func summary(for kind: AutomationKind) -> String {
    if kind == .daily { return summary }
    let number = missing % 100
    let word = (11...14).contains(number) ? "поручений" :
      missing % 10 == 1 ? "поручение" : (2...4).contains(missing % 10) ? "поручения" : "поручений"
    var items = [String]()
    if missing > 0 { items.append("\(missing) \(word) без задач") }
    if conflicts > 0 { items.append("Расхождений — \(conflicts)") }
    if items.isEmpty { items.append("В проверенных материалах нет новых поручений и расхождений.") }
    if limited { items.append("Проверена только часть материалов.") }
    return items.joined(separator: " · ")
  }

  var summary: String {
    var body = "Открыто задач — \(open), из них просрочено — \(overdue). Завершено — \(done)."
    body += "\nПоручений без задачи — \(missing). Расхождений — \(conflicts)."
    if limited { body += "\nЧасть материалов недоступна или выходит за пределы проверки." }
    return body
  }
}

extension Attachment {
  var meetingToken: String { ProjectInsight.hash(["meeting", logicalID]) }
}

extension ProjectInsight {
  var approvalID: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let details = (try? encoder.encode(links)) ?? Data()
    return Self.hash([id, discussion, details.base64EncodedString()])
  }
}

struct AutomationRun: Identifiable, Equatable, Codable, Sendable {
  enum Step: String, Codable, CaseIterable, Sendable { case inspect, compare, deliver }
  enum State: String, Codable, Sendable {
    case running, review, done, stopped, cancelled
    var label: String {
      switch self {
      case .running: "Выполняется"
      case .review: "Нужно подтверждение"
      case .done: "Готово"
      case .stopped: "Остановлено"
      case .cancelled: "Отменено"
      }
    }
  }
  enum Reason: String, Codable, Sendable {
    case changed, access, sources, storage, cancelled, disabled, interrupted
    var label: String {
      switch self {
      case .changed: "Материалы изменились. Для свежего результата запусти проверку заново."
      case .access: "Нет доступа к проекту или источнику."
      case .sources: "Материалы пока недоступны. Повтори после восстановления доступа."
      case .storage: "Не удалось сохранить результат."
      case .cancelled: "Запуск отменён вручную."
      case .disabled: "Сценарий выключен."
      case .interrupted: "Проверка прервалась."
      }
    }
  }
  struct Receipt: Codable, Equatable, Sendable {
    let choice: String
    let created: Int?
    let approved: Bool
    let date: Date
  }
  var id = UUID()
  let project: UUID
  let kind: AutomationKind
  let event: String
  let started: Date
  var state = State.running
  var completed: [Step] = []
  var reason: Reason?
  var stops: [Reason] = []
  var report: AutomationReport?
  var inputDigest: String?
  var receipts: [Receipt] = []
  var pending: [String] { (report?.choices ?? []).filter { id in !receipts.contains { $0.choice == id } } }
  var next: Step? { Step.allCases.first { !completed.contains($0) } }
  var terminal: Bool { state == .done || state == .cancelled }
  var delivered: Bool { completed.contains(.deliver) }
  var meeting: String? { kind == .meeting ? event : nil }
  /// A run describes a past observation. The current task count belongs to
  /// the board. Show decisions separately so a created card is never reported
  /// as a new missing task after approval.
  var resultSummary: String {
    if let reason { return reason.label }
    guard let report, delivered else { return state.label }
    var lines: [String] = []
    if kind == .daily || receipts.isEmpty {
      lines.append("На момент проверки\n" + report.summary(for: kind))
    } else if report.limited {
      lines.append("Проверена только часть материалов.")
    }
    if !receipts.isEmpty {
      let cards = receipts.filter { $0.created != nil }.count
      let resolved = receipts.filter { $0.approved && $0.created == nil }.count
      let skipped = receipts.filter { !$0.approved }.count
      var status: [String] = []
      if cards > 0 { status.append("Создано задач — \(cards)") }
      if resolved > 0 { status.append("Проверено расхождений — \(resolved)") }
      if skipped > 0 { status.append("Пропущено — \(skipped)") }
      if !pending.isEmpty { status.append("Осталось проверить — \(pending.count)") }
      lines.append(status.joined(separator: " · "))
    }
    return lines.joined(separator: "\n")
  }

  mutating func stop(_ reason: Reason) {
    self.reason = reason
    stops.append(reason)
    state = reason == .cancelled || reason == .disabled ? .cancelled : .stopped
  }
}

struct AutomationBook: Equatable, Codable, Sendable {
  var rules: [AutomationRule] = []
  var runs: [AutomationRun] = []
  func rule(_ kind: AutomationKind) -> AutomationRule? { rules.first { $0.kind == kind } }
  func run(_ id: UUID) -> AutomationRun? { runs.first { $0.id == id } }

  mutating func decide(_ row: ProjectInsight, approved: Bool, created: Int? = nil, at now: Date = .now) {
    let key = row.approvalID
    for i in runs.indices where runs[i].project == row.project && runs[i].state == .review && runs[i].pending.contains(key) {
      runs[i].receipts.append(.init(choice: key, created: created, approved: approved, date: now))
      if runs[i].pending.isEmpty { runs[i].state = .done }
    }
  }

  mutating func trim() {
    var terminalCount = 0
    runs = runs.filter { run in
      guard run.terminal else { return true }
      terminalCount += 1
      return terminalCount <= 100
    }
  }
}

/// An ephemeral offer is not a receipt. Neither the excerpt nor an
/// approval capability is stored on disk.
struct AutomationOffer: Equatable, Identifiable, Sendable {
  let row: ProjectInsight
  let run: UUID
  let version: UUID
  let memory: String?
  let access: String?
  var id: String { row.id }
  var title: String { row.title }
}

struct AutomationPreview {
  let revision: UUID
  let kind: AutomationKind
  let hour: Int
  let scan: InsightScan
  let event: String?
  let report: AutomationReport
  let rule: AutomationRule?
}
