import Foundation

/// The passage ID pins the chunk and version. Within it, store only a bounded
/// text range and a fingerprint. If the text cannot be located uniquely, the
/// viewer highlights the entire original passage as it did for older chats.
struct DocumentHighlight: Codable, Hashable, Sendable {
  let start: Int
  let length: Int
  let digest: String

  init?(in source: String, excerpt: String, filename: String) {
    guard !excerpt.isEmpty, source != excerpt, source.utf8.count <= 256_000 else { return nil }
    var evidence = excerpt.clean
    if WorkspaceTable.supports(filename), let header = source.split(whereSeparator: \.isNewline).first,
       let table = WorkspaceTable(String(header)) {
      let lines = excerpt.split(whereSeparator: \.isNewline)
      if lines.count >= 2, lines[0] == header, lines.dropFirst().allSatisfy({ table.cells(String($0)) != nil }) {
        evidence = String(excerpt[lines[1].startIndex...]).clean
      }
    }
    guard !evidence.isEmpty, evidence.utf8.count <= 16_384,
          let match = source.range(of: evidence, options: .literal),
          match == source.range(of: evidence, options: [.literal, .backwards]) else { return nil }
    start = source.distance(from: source.startIndex, to: match.lowerBound)
    length = source.distance(from: match.lowerBound, to: match.upperBound)
    digest = WorkspaceMemory.lineDigest(evidence)
  }

  /// ScrollViewReader aligns the same normalized point in the target and
  /// viewport. Index by row, not character count, for tables with uneven cells.
  func verticalAnchor(in source: String, filename: String) -> Double {
    guard let range = range(in: source) else { return 0 }
    if let grid = WorkspaceTable.Display(source, filename: filename, highlight: self),
       let row = grid.selected {
      return (Double(row) + 1.5) / (Double(grid.rows.count) + 1)
    }
    guard source.count > 420 else { return 0 }
    let offset = source.distance(from: source.startIndex, to: range.lowerBound)
    return (Double(offset) + Double(min(length, 100)) / 2) / Double(source.count)
  }

  func range(in source: String) -> Range<String.Index>? {
    guard source.utf8.count <= 256_000, (0...256_000).contains(start), (1...16_384).contains(length),
          let a = source.index(source.startIndex, offsetBy: start, limitedBy: source.endIndex),
          let b = source.index(a, offsetBy: length, limitedBy: source.endIndex),
          WorkspaceMemory.lineDigest(String(source[a..<b])) == digest else { return nil }
    return a..<b
  }
}

/// Previous CSV imports have overlapping plain-text chunks. On reopening an
/// older link, use its original offset + digest before looking for the same
/// evidence in the new row-aligned representation of the *same version*.
struct DocumentSelection {
  var passages: [WorkspacePassage] = []
  var id: String?
  var highlight: DocumentHighlight?

  static func resolve(_ pages: [WorkspacePassage], id: String?, highlight: DocumentHighlight?,
                      filename: String) -> Self {
    let current = Self(passages: pages, id: id, highlight: highlight)
    guard let highlight, let i = pages.firstIndex(where: { $0.id == id }),
          let original = pages[i].original, WorkspaceTable.supports(filename),
          highlight.range(in: pages[i].text) == nil,
          let range = highlight.range(in: original.text) else { return current }

    let quote = String(original.text[range])
    let neighbours = max(0, i - 1)...min(pages.count - 1, i + 1)
    let candidates = pages[neighbours].filter {
      $0.original != nil && $0.text.range(of: quote, options: .literal) != nil
    }
    if candidates.count == 1, let page = candidates.first,
       let pin = DocumentHighlight(in: page.text, excerpt: quote, filename: filename),
       pin.digest == highlight.digest, pin.length == highlight.length {
      return Self(passages: pages, id: page.id, highlight: pin)
    }

    // Duplicated rows or a quotation over a page break cannot be moved
    // safely. Keep the old layout for the entire view, avoiding a gap or
    // double-counted lines at the boundary of the original chunk.
    let originalPages = pages.map { page -> WorkspacePassage in
      guard let source = page.original else { return page }
      return WorkspacePassage(id: page.id, location: source.location, text: source.text)
    }
    return Self(passages: originalPages, id: id, highlight: highlight)
  }
}

extension WorkspaceTable {
  static func supports(_ filename: String) -> Bool {
    ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased())
  }

  struct Display {
    let rows: [[String]]
    let selectedRows: Set<Int>
    var selected: Int? { selectedRows.min() }

    /// Only render a complete, rectangular, unambiguous excerpt. A malformed
    /// line must not silently disappear, nor be shown under another column.
    init?(_ text: String, filename: String, highlight: DocumentHighlight?) {
      guard WorkspaceTable.supports(filename), text.utf8.count <= 65_536 else { return nil }
      let lines = text.split(whereSeparator: \.isNewline)
      guard (2...100).contains(lines.count), let first = lines.first,
            let table = WorkspaceTable(String(first)) else { return nil }
      var grid = [table.header]
      let range = highlight?.range(in: text)
      var matches: Set<Int> = []
      for line in lines.dropFirst() {
        guard let values = table.cells(String(line)) else { return nil }
        if let range, range.overlaps(line.startIndex..<line.endIndex) { matches.insert(grid.count) }
        grid.append(values)
      }
      rows = grid
      selectedRows = matches
    }
  }
}
