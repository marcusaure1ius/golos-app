import Foundation

extension LocalAnswerEngine {
  static let priceTerms = ["руб.", "рубл", "₽", "стоит", "стоимост", "цена", "евро", "доллар", "бюджет"]

  static func tableHeader(_ item: Evidence) -> WorkspaceTable? {
    let filename = item.link.document?.filename ?? item.link.url?.lastPathComponent ?? ""
    guard ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased()),
          let line = item.text.split(maxSplits: 1, whereSeparator: \.isNewline).first else { return nil }
    return WorkspaceTable(String(line))
  }

  static func tableKeys(_ query: LocalQuestion, item: Evidence) -> [String]? {
    let filename = item.link.document?.filename ?? item.link.url?.lastPathComponent ?? ""
    guard ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased()) else { return nil }
    return Array(WorkspaceEvidenceFocus.tableKeys(query.terms))
  }

  static func matches(_ term: String, in words: Set<String>) -> Bool {
    if term.count < 4 || term.contains(where: \.isNumber) { return words.contains(term) }
    if let stem = LocalQuestion.shortModifier(term) {
      return words.contains { LocalQuestion.shortModifier($0) == stem }
    }
    if words.contains(where: { $0.hasPrefix(term) }) { return true }
    guard let other = LocalQuestion.alternateRoot(term) else { return false }
    return words.contains { $0 == other || ($0.hasPrefix(other) && LocalQuestion.root($0) == other) }
  }

  /// An indexed chunk frequently contains multiple unrelated rows/paragraphs.
  /// Use the unmodified matching sentence, retaining the original citation ID.
  static func focusedText(of item: Evidence, query: LocalQuestion, focus: WorkspaceEvidenceFocus) -> String {
    let source = item.text
    let focus = focus.inSource(title: item.title, body: source)
    guard (!query.summary || query.detail != .general), !source.isEmpty else { return source }
    let lines = source.split(whereSeparator: \.isNewline).map(String.init)
    let specific = tableKeys(query, item: item)
    let table = specific != nil
    let header = table ? tableHeader(item) : nil
    var best: String?
    var score = 0
    let rowKeys = query.pricing && table ? Set(specific ?? []) : []
    for line in lines {
      let tokens = table ? [line] : sentences(in: line)
      for part in tokens {
        guard part != header?.line, focus.supports(part, terms: query.terms, header: header, rowKeys: rowKeys) else { continue }
        let lower = LocalQuestion.normalize(part)
        if LocalQuestion.containsPhrase(query.literal ?? query.normalized, in: lower) { return part }
        if query.literal != nil { continue }
        let words = Set(LocalQuestion.words(lower))
        var value = query.detail == .general ? 0 : 1
        for term in query.terms where matches(term, in: words) {
          value += table ? (specific?.contains(term) == true ? 50 : 4) : 30
        }
        if query.pricing && LocalQuestion.has(lower, priceTerms) { value += 14 }
        if query.decisions && LocalQuestion.has(lower, decisionTerms) { value += 14 }
        if query.when && LocalQuestion.has(lower, deadlineTerms) { value += 15 }
        if (query.people || query.wantsActions) && LocalQuestion.has(lower, actionTerms) { value += 16 }
        if table && lower.contains(where: \.isNumber) { value += 3 }
        if value > score {
          score = value
          best = part
        }
      }
    }
    return best ?? (!focus.requiresEvidence && rowKeys.isEmpty ? source : "")
  }

  private static func sentences(in line: String) -> [String] {
    var start = line.startIndex
    var parts = [String]()
    for index in line.indices where ".?!…".contains(line[index]) {
      let next = line.index(after: index)
      guard next < line.endIndex, line[next].isWhitespace else { continue }
      let part = line[start...index]
      guard part.count >= 7, part.split(whereSeparator: \.isWhitespace).last?.count ?? 0 > 2 else { continue }
      parts.append(String(part).clean)
      start = next
    }
    if start < line.endIndex { parts.append(String(line[start...]).clean) }
    return parts
  }
}
