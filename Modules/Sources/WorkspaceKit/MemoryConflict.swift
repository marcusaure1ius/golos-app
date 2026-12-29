import Foundation

extension WorkspaceMemory {
  public struct Conflict: Sendable {
    public let first: Fact
    public let second: Fact
    public init(_ first: Fact, _ second: Fact) { self.first = first; self.second = second }
  }

  /// A warning is justified only for two comparable assertions. Different
  /// parameters, qualifiers, ranges and speculative text are not negations.
  public static func inconsistent(_ first: String, _ second: String) -> Bool {
    guard first.utf8.count <= 2000, second.utf8.count <= 2000 else { return false }
    return comparable(first, second)
  }

  private static func comparable(_ first: String, _ second: String) -> Bool {
    func tokens(_ text: String) -> [String]? {
      let t = LocalQuestion.normalize(text)
      guard !text.contains("?"), !text.contains("\n"),
            !LocalQuestion.has(t, ["возможно", "если ", "например", "предлага", "рассмотр", "обсуд",
                "отмен", "гипотез", "раньше", "было ", "тестов", "не факт", "вероят", "допустим", "либо "]) else { return nil }
      let words = t.matches(of: #/[\p{L}]+|[+-]?\d+(?:[.,]\d+)?|[%/<>≤≥=]/#).map { String($0.output) }
      guard words.count >= 3, words.count <= 36 else { return nil }
      return words
    }
    guard let a = tokens(first), let b = tokens(second), a != b else { return false }
    if a.count != b.count {
      let long = a.count > b.count ? a : b
      let short = a.count > b.count ? b : a
      return long.filter { $0 == "не" }.count == 1 && !short.contains("не") && long.filter { $0 != "не" } == short
    }
    let different = a.indices.filter { a[$0] != b[$0] }
    guard different.count == 1, let i = different.first else { return false }
    if [["да","нет"],["разрешено","запрещено"],["включено","выключено"],["онлайн","офлайн"]]
        .contains(where: { $0.contains(a[i]) && $0.contains(b[i]) }) { return true }
    func number(_ s: String) -> Decimal? {
      guard s.wholeMatch(of: #/[+-]?\d+(?:[.,]\d+)?/#) != nil else { return nil }
      return Decimal(string: s.replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX"))
    }
    guard let x = number(a[i]), let y = number(b[i]), x != y,
          a.compactMap(number).count == 1, !a.contains("не"), !a.contains("до") || a.contains("срок") else { return false }
    return true
  }
}

extension WorkspaceMemory.Fact {
  var presentation: String {
    ([text] + qualifications + participants).joined(separator: " · ")
  }
}

extension Model {
  /// Never present one side of an unresolved conflict as authoritative when
  /// only the other side has gone stale. Recompute on the next verified read.
  func conflictAnswer(_ snapshot: WorkspaceMemory.Snapshot, for query: LocalQuestion,
                      selected: [Attachment] = []) -> LocalAnswer? {
    var body = [String](), refs = [Attachment]()
    for pair in snapshot.conflicts {
      guard query.requestsBrief || query.wantsFact(pair.first) || query.wantsFact(pair.second) else { continue }
      guard let a = verifiedLinks(for: pair.first), let b = verifiedLinks(for: pair.second),
            (a + b).allSatisfy({ ref in selected.isEmpty || selected.contains { $0.includesPassage(ref) } }),
            Set(refs + a + b).count <= 8 else { continue }
      func claim(_ fact: WorkspaceMemory.Fact, _ links: [Attachment]) -> String {
        var marks = ""
        for link in links {
          if !refs.contains(link) { refs.append(link) }
          if let index = refs.firstIndex(of: link) { marks += " [\(index + 1)]" }
        }
        return "- " + AgentRun.literal(String(fact.presentation.prefix(450))) + marks
      }
      body.append(claim(pair.first, a) + "\n" + claim(pair.second, b))
      if body.count == (query.short ? 1 : 3) { break }
    }
    guard !body.isEmpty else { return nil }
    return LocalAnswer(text: "**В источниках есть расхождение**\n\n" + body.joined(separator: "\n\n") +
      "\n\nКакая версия актуальна? Уточни решение в памяти проекта.", sources: refs, memoryProjectID: uid)
  }
}
