import Foundation
import WorkspaceKit

/// Narrow the text shown to the user and transmitted to the provider together.
/// Keep the original hit for revision, ownership and source navigation checks.
nonisolated struct QuestionExcerpt {
    private let terms: Set<String>
    private let exact: Set<String>
    private let literal: String?
    private let pattern: NSRegularExpression?
    let broad: Bool

    private let focus: WorkspaceEvidenceFocus

    init(question: String, query: String, literal: String?, summarize: Bool, focus: WorkspaceEvidenceFocus? = nil) {
        self.focus = focus ?? WorkspaceEvidenceFocus(question: question)
        let tokens = Set(Self.tokens(query).prefix(20))
        terms = tokens
        exact = Set(tokens.filter { $0.contains(where: \.isNumber) })
        self.literal = literal.map(Self.normalize)
        self.pattern = self.literal.flatMap {
            try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: $0) + #"(?![\p{L}\p{N}])"#)
        }
        broad = summarize && literal == nil && exact.isEmpty && !self.focus.requiresEvidence
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func tokens(_ value: String) -> [String] {
        normalize(value).split { !$0.isNumber && !$0.isLetter }.map(String.init)
    }

    private func matches(_ term: String, _ words: Set<String>) -> Bool {
        if term.count < 4 || exact.contains(term) { return words.contains(term) }
        return words.contains { $0.hasPrefix(term) }
    }

    private func matchesLiteral(_ text: String) -> Bool {
        guard literal != nil else { return true }
        guard let pattern else { return false }
        let body = Self.normalize(text)
        return pattern.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil
    }

    /// Adjacent sentences in a single extracted paragraph can mention
    /// different identifiers. Split only at punctuation followed by a space,
    /// keeping decimal points and file names intact.
    private func sentences(_ line: String) -> [String] {
        var result = [String]()
        var start = line.startIndex
        for end in line.indices where ".!?…".contains(line[end]) {
            let next = line.index(after: end)
            guard next < line.endIndex, line[next].isWhitespace else { continue }
            let piece = line[start...end]
            guard piece.split(whereSeparator: \.isWhitespace).last?.count ?? 0 > 2 else { continue }
            result.append(String(piece))
            start = line[next...].firstIndex { !$0.isWhitespace } ?? line.endIndex
        }
        if start < line.endIndex { result.append(String(line[start...])) }
        return result
    }

    func score(_ text: String) -> Int {
        let words = Set(Self.tokens(text))
        guard exact.isSubset(of: words), matchesLiteral(text) else { return 0 }
        return terms.reduce(0) { $0 + (matches($1, words) ? 1 : 0) }
    }

    func excerpt(for hit: KnowledgeSearchHit) -> String? {
        let body = hit.displayChunk.text
        let focus = focus.inSource(title: hit.source.title, body: body)
        if broad { return body }
        let filename = hit.source.document?.originalName ?? ""
        let table = ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased())
        let words = Set(Self.tokens(body))
        guard exact.isSubset(of: words), matchesLiteral(body) else { return nil }
        // The model receives exactly the text shown in the preview. Reject
        // mere semantic neighbours with no word support rather than sending
        // extra unrelated text. Broad summaries are explicit above.
        if !hit.matchedWords && !hit.semanticLead && score(body) == 0 { return nil }
        let rows = body.split(whereSeparator: \.isNewline).map(String.init)
        let lines = table ? rows : rows.flatMap(sentences)
        guard table || lines.count > 1 else { return focus.supports(body, terms: Array(terms)) ? body : nil }
        let hasLabels = hit.displayChunk.ordinal == 0 || hit.displayChunk.location.firstRow != nil
        let header = table && hasLabels ? lines.first.flatMap(WorkspaceTable.init) : nil
        let specific = table ? WorkspaceEvidenceFocus.tableKeys(terms) : terms
        if specific.isEmpty && exact.isEmpty && literal == nil && !focus.requiresEvidence { return body }
        var scored: [(String, Int)] = []
        for line in lines {
            guard line != header?.line, focus.supports(line, terms: Array(terms), header: header, rowKeys: table ? specific : []) else { continue }
            let lineWords = Set(Self.tokens(line))
            guard exact.isSubset(of: lineWords), matchesLiteral(line) else { continue }
            let score = specific.reduce(0) { $0 + (matches($1, lineWords) ? 1 : 0) }
            if score > 0 || literal != nil { scored.append((line, score)) }
        }
        guard let best = scored.map(\.1).max() else {
            if table || !exact.isEmpty || literal != nil || focus.requiresEvidence { return nil }
            return body
        }
        var result = scored.filter { $0.1 == best }.map(\.0)
        // A header without any numbers can still be a data row. Only include a
        // recognized header from the beginning of a table, never an adjacent row.
        if let header, !result.contains(header.line), result.allSatisfy({ header.cells($0) != nil }) {
            result.insert(header.line, at: 0)
        }
        return result.joined(separator: "\n")
    }
}
