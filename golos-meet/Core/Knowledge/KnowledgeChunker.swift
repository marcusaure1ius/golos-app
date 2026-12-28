import Foundation
import CryptoKit
import WorkspaceKit

nonisolated enum KnowledgeChunker {
    /// Character bounds, not token bounds. The embedding adapter must additionally
    /// enforce its tokenizer's limit. Blocks never cross page/paragraph boundaries.
    static func chunks(from document: ExtractedDocument, sourceID: UUID,
                       maxCharacters: Int = 1200, overlap: Int = 160,
                       tableFilename: String? = nil, onBlock: ((Int) -> Void)? = nil) -> [KnowledgeChunk] {
        precondition(maxCharacters > 0 && overlap >= 0 && overlap < maxCharacters)
        if let filename = tableFilename, ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased()),
           document.blocks.count == 1, let input = document.blocks.first?.text,
           let pages = tablePages(input, sourceID: sourceID, hash: document.contentHash, limit: maxCharacters) {
            if let onBlock { for _ in pages { onBlock(0) } }
            return pages
        }
        var result: [KnowledgeChunk] = []
        for (blockIndex, block) in document.blocks.enumerated() {
            let characters = Array(block.text)
            var start = 0
            while start < characters.count {
                var end = min(start + maxCharacters, characters.count)
                // Prefer a word boundary while keeping enough room to advance
                // beyond the overlap even for long words and unbroken OCR text.
                if end < characters.count {
                    let lower = start + max(overlap + 1, maxCharacters / 2)
                    if lower < end,
                       let boundary = (lower..<end).reversed().first(where: { characters[$0].isWhitespace }) {
                        end = boundary
                    }
                }
                let text = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    let key = "\(sourceID.uuidString)|\(document.contentHash)|\(blockIndex)|\(start)|\(end)"
                    let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
                    result.append(KnowledgeChunk(id: id, sourceID: sourceID, revision: document.contentHash,
                                                 ordinal: result.count, text: text, location: block.location))
                    onBlock?(blockIndex)
                }
                if end == characters.count { break }
                start = end - overlap
            }
        }
        return result
    }

    /// Older imports split tables as plain text with 160 overlapping characters.
    /// Preserve every stored chunk and its ID for previous chat links, vectors
    /// and memory. Derive a view consisting only of complete rows from the same
    /// version. Ambiguous boundaries leave the original view untouched.
    static func legacyTablePages(_ chunks: [KnowledgeChunk], filename: String?) -> [String: KnowledgeChunk] {
        guard let filename, ["csv", "tsv"].contains((filename as NSString).pathExtension.lowercased()),
              chunks.count > 1, let first = chunks.first, first.location.firstRow == nil,
              let line = first.text.split(maxSplits: 1, whereSeparator: \.isNewline).first,
              let schema = WorkspaceTable(String(line)) else { return [:] }
        var result: [String: KnowledgeChunk] = [:]
        var nextRow = 2
        for (index, chunk) in chunks.enumerated() {
            guard !Task.isCancelled, chunk.ordinal == index, chunk.sourceID == first.sourceID,
                  chunk.revision == first.revision, chunk.location.firstRow == nil else { return [:] }
            let text = chunk.text
            let start: String.Index
            if index == 0 {
                guard let newline = text.firstIndex(where: \.isNewline) else { return [:] }
                start = text.index(after: newline)
            } else {
                // Trimming spaces or a line break in the old chunker may
                // shorten the overlap. Never guess on repetitive boundaries.
                let previous = chunks[index - 1].text
                let lengths = (156...160).filter { length in
                    let part = text.prefix(length)
                    return part.count == length && previous.suffix(length) == part
                }
                guard lengths.count == 1, let length = lengths.first,
                      let newline = text.prefix(length).lastIndex(where: \.isNewline) else { return [:] }
                start = text.index(after: newline)
            }
            let end = index == chunks.count - 1 ? text.endIndex : text.lastIndex(where: \.isNewline)
            guard let end, end > start else { return [:] }
            let rows = text[start..<end].split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard rows.allSatisfy({ schema.cells(String($0)) != nil }) else { return [:] }
            let location = KnowledgeLocation(firstRow: nextRow, lastRow: nextRow + rows.count - 1)
            result[chunk.id] = KnowledgeChunk(id: chunk.id, sourceID: chunk.sourceID, revision: chunk.revision,
                ordinal: chunk.ordinal, text: schema.line + "\n" + rows.joined(separator: "\n"), location: location)
            nextRow += rows.count
        }
        return result
    }

    /// Never cut a price or a product name in half, and never repeat data
    /// in two chunks. If the schema is ambiguous we keep the original plain
    /// text path. The original document and its hash are never rewritten.
    private static func tablePages(_ input: String, sourceID: UUID, hash: String, limit: Int) -> [KnowledgeChunk]? {
        guard let firstBreak = input.firstIndex(where: \.isNewline) else { return nil }
        let header = String(input[..<firstBreak]).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
        guard header.count <= limit / 3, let schema = WorkspaceTable(header) else { return nil }
        var chunks = [KnowledgeChunk]()
        let headerSize = header.count
        var page = header
        var size = headerSize
        var firstRow = 2
        var row = 2
        func finish() {
            let key = "\(sourceID.uuidString)|\(hash)|table1|\(firstRow)|\(row - 1)"
            let id = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            let location = KnowledgeLocation(firstRow: firstRow, lastRow: row - 1)
            chunks.append(.init(id: id, sourceID: sourceID, revision: hash,
                                ordinal: chunks.count, text: page, location: location))
        }
        var next = input.index(after: firstBreak)
        while next < input.endIndex {
            if Task.isCancelled { return [] }
            let end = input[next...].firstIndex(where: \.isNewline) ?? input.endIndex
            let line = String(input[next..<end])
            let addition = 1 + line.count
            guard schema.cells(line) != nil, headerSize + addition <= limit else { return nil }
            if size + addition > limit || row - firstRow >= 99 {
                finish()
                firstRow = row
                page = header
                size = headerSize
            }
            page += "\n" + line
            size += addition
            row += 1
            next = end < input.endIndex ? input.index(after: end) : end
        }
        guard row > firstRow else { return nil }
        finish()
        return chunks
    }
}
