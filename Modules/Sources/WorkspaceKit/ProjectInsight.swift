import CryptoKit
import Foundation

/// Keep excerpts in memory only. Persistence uses an opaque fingerprint, scoped
/// to an immutable project ID. Re-indexing the same text must not page the user.
struct ProjectInsight: Identifiable, Equatable, Sendable {
  struct Evidence: Equatable, Sendable {
    let fragment: String
    let source: Attachment
  }
  enum Kind: Equatable, Sendable {
    case missing(title: String, actor: String, due: String)
    case conflict
  }
  let id: String
  let project: UUID
  let kind: Kind
  let evidence: [Evidence]
  var links: [Attachment] { evidence.map(\.source) }
  var title: String {
    switch kind {
    case .missing(let title, _, _): return "Нет задачи · " + title
    case .conflict: return "В проекте есть расхождение"
    }
  }
  var reason: String {
    switch kind {
    case .missing(_, let actor, let due):
      return "На встрече договорились, но такой задачи в проекте нет.\n\(actor) · \(due)"
    case .conflict:
      return "В источниках разные условия. Проверь оба фрагмента и уточни, какой действует."
    }
  }
  var discussion: String {
    ([title, reason] + evidence.map { $0.source.name + " — " + $0.fragment }).joined(separator: "\n")
  }

  init(project: UUID, kind: Kind, evidence: [Evidence]) {
    self.project = project
    self.kind = kind
    self.evidence = evidence
    let content: [String]
    switch kind {
    case let .missing(title, actor, due):
      content = ["commitment", AgentEdit.key(title), actor, due]
    case .conflict:
      content = ["conflict"] + evidence.map { $0.source.logicalID + "\n" + LocalQuestion.normalize($0.fragment) }.sorted()
    }
    id = Self.hash([project.uuidString] + content)
  }

  static func hash(_ values: [String]) -> String {
    var hash = SHA256()
    for value in values {
      hash.update(data: Data("\(value.utf8.count):".utf8))
      hash.update(data: Data(value.utf8))
    }
    return Data(hash.finalize()).base64EncodedString()
  }
}

extension Attachment {
  /// Distinct from the revision-bearing identity used for validation.
  var logicalID: String {
    if let meetingID { return "m:" + meetingID.uuidString }
    if let recordingID { return "r:" + recordingID }
    if let document { return "d:" + document.id.uuidString }
    if let url { return "f:" + url.absoluteString }
    if let taskID { return "t:" + String(taskID) }
    return "other:" + kind.rawValue
  }
}

struct InsightComparison: Sendable {
  typealias Evidence = ProjectInsight.Evidence
  let project: UUID
  let tasks: [Work]
  var lines = [AgentLine]()
  var materials = [Evidence]()
  var facts = [Evidence]()
  var conflicts = [[Evidence]]()
  var partial = false
  var truncatedMeetings = false
  var limit = 40

  // Match only an explicit decision with comparable scope and a single,
  // verifiable difference. No semantic guesses based on similar titles.
  private func decision(_ text: String) -> String? {
    let line = text.clean
    guard line.utf8.count <= 1_500, !line.contains("?"),
          let prefix = line.prefixMatch(of: #/^(?i:решили|договорились|решение|утвердили|согласовали|фиксируем|приняли решение)(?:\s*[:—,-]\s*|\s+)(?:(?i:что)\s+)?/#) else { return nil }
    let statement = String(line[prefix.range.upperBound...]).clean
    guard !LocalQuestion.has(LocalQuestion.normalize(statement), ["не решили", "не принято", "отлож", "не договорились"]) else { return nil }
    return statement
  }

  private func topic(_ text: String) -> String {
    let switches: Set<String> = ["да", "нет", "разрешено", "запрещено", "включено", "выключено", "онлайн", "офлайн", "не"]
    return LocalQuestion.words(LocalQuestion.normalize(text))
      .filter { !switches.contains($0) && !$0.allSatisfy(\.isNumber) }.joined(separator: " ")
  }

  func compare() throws -> (rows: [ProjectInsight], limited: Bool) {
    var result = [ProjectInsight](), seen = Set<String>()
    var limited = partial || truncatedMeetings
    func append(_ row: ProjectInsight) {
      guard seen.insert(row.id).inserted else { return }
      guard result.count < limit else { limited = true; return }
      result.append(row)
    }
    if !truncatedMeetings {
      let (proposals, incomplete) = try MeetingCommitment.review(lines, tasks: tasks)
      if incomplete { limited = true }
      for item in proposals where !incomplete && item.outcome == .proposed && !item.title.clean.isEmpty {
        guard item.actor.count <= 80 else { limited = true; continue }
        append(.init(project: project, kind: .missing(title: item.title, actor: item.actor, due: item.deadline),
                     evidence: item.evidence.map { Evidence(fragment: $0.quote, source: $0.source) }))
      }
    }
    for pair in conflicts where pair.count == 2 {
      append(.init(project: project, kind: .conflict, evidence: pair))
    }
    var choices = [String: Evidence]()
    for claim in facts {
      let text = decision(claim.fragment) ?? claim.fragment
      choices[topic(text)] = .init(fragment: text, source: claim.source)
    }
    // For a given subject compare the latest decision, not every obsolete one.
    var ambiguous = Set<String>()
    var dates = [String:Date]()
    for line in lines.sorted(by: { $0.date < $1.date }) {
      try Task.checkCancellation()
      guard let statement = decision(line.text) else { continue }
      let key = topic(statement)
      if dates[key] == line.date, let old = choices[key], WorkspaceMemory.inconsistent(old.fragment, statement) {
        ambiguous.insert(key)
      } else if dates[key] != line.date { ambiguous.remove(key) }
      dates[key] = line.date
      choices[key] = Evidence(fragment: statement, source: line.source)
    }
    guard !choices.isEmpty else { return (result, limited) }
    func inspect(_ item: Evidence) {
      guard item.fragment.utf8.count <= 2_000 else { return }
      let value = decision(item.fragment) ?? item.fragment
      let key = topic(value)
      guard !key.isEmpty, !ambiguous.contains(key), let claim = choices[key],
            claim.source.logicalID != item.source.logicalID,
            WorkspaceMemory.inconsistent(claim.fragment, value) else { return }
      append(.init(project: project, kind: .conflict, evidence: [claim, item]))
    }
    for card in tasks where card.stage != .done {
      try Task.checkCancellation()
      let link = Attachment(card)
      for part in [card.name] + card.note.split(whereSeparator: \.isNewline).prefix(15).map(String.init) {
        inspect(.init(fragment: part, source: link))
      }
    }
    for line in materials {
      try Task.checkCancellation()
      inspect(line)
    }
    return (result, limited)
  }
}
