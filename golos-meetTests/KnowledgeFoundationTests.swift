import Foundation
import Testing
@testable import golos_meet

@Suite struct KnowledgeFoundationTests {
    @Test func cloudAccessIsExplicitAndSharedSourcesObeyAllOwners() {
        let local = KnowledgeProject(name: "Закрытый проект")
        let ask = KnowledgeProject(name: "С подтверждением", cloudPolicy: .askEveryTime)
        let allowed = KnowledgeProject(name: "Открытый", cloudPolicy: .allowSelectedContext)
        #expect(local.cloudPolicy == .localOnly)
        #expect(!KnowledgeEgress.permitsGeneration(ownerProjectIDs: [local.id], projects: [local],
                                                  approvedProjectIDs: [local.id]))
        #expect(!KnowledgeEgress.permitsGeneration(ownerProjectIDs: [ask.id], projects: [ask]))
        #expect(KnowledgeEgress.permitsGeneration(ownerProjectIDs: [ask.id], projects: [ask],
                                                 approvedProjectIDs: [ask.id]))
        #expect(KnowledgeEgress.permitsGeneration(ownerProjectIDs: [allowed.id], projects: [allowed]))
        #expect(!KnowledgeEgress.permitsGeneration(ownerProjectIDs: [allowed.id, local.id],
                                                  projects: [allowed, local]))
        #expect(!KnowledgeEgress.permitsGeneration(ownerProjectIDs: [UUID()], projects: [allowed]))
        #expect(!KnowledgeEgress.permitsGeneration(ownerProjectIDs: [], projects: [allowed]))
    }

    @Test func chunksPreservePagesAndHaveStableRevisionDependentIDs() {
        let id = UUID()
        let document = ExtractedDocument(title: "Документ", contentHash: "revision1", blocks: [
            .init(text: String(repeating: "Проект проверяет расчёты. ", count: 30), location: .init(page: 1)),
            .init(text: "На второй странице принято решение.", location: .init(page: 2)),
        ])
        let chunks = KnowledgeChunker.chunks(from: document, sourceID: id, maxCharacters: 100, overlap: 20)
        #expect(chunks.count > 2)
        #expect(chunks.allSatisfy { $0.text.count <= 100 && !$0.text.isEmpty })
        #expect(chunks.last?.location.page == 2)
        #expect(chunks.dropLast().allSatisfy { $0.location.page == 1 })
        #expect(chunks == KnowledgeChunker.chunks(from: document, sourceID: id, maxCharacters: 100, overlap: 20))
        #expect(Set(chunks.map(\.id)).count == chunks.count)
        let changed = ExtractedDocument(title: document.title, contentHash: "revision2", blocks: document.blocks)
        #expect(chunks.first?.id != KnowledgeChunker.chunks(from: changed, sourceID: id).first?.id)
    }

    @Test func chunkingDoesNotLoseUnbrokenTextOrSplitUnicodeCharacters() {
        let text = String(repeating: "👨‍👩‍👧‍👦ё漢", count: 60)
        let doc = ExtractedDocument(title: "x", contentHash: "hash", blocks: [.init(text: text)])
        let chunks = KnowledgeChunker.chunks(from: doc, sourceID: UUID(), maxCharacters: 15, overlap: 0)
        #expect(chunks.map(\.text).joined() == text)
        #expect(chunks.allSatisfy { $0.text.count <= 15 })
    }

    @Test func tablePagesKeepRowsWholeWithColumnLabelsAndExactSourcePositions() throws {
        for (file, sep) in [("Стоимость.csv", ";"), ("Стоимость.tsv", "\t")] {
            let header = "Тариф" + sep + "Цена"
            let rows = (1...241).map { "\"План \($0), весна\"" + sep + "\($0)" }
            let doc = ExtractedDocument(title: "Стоимость", contentHash: "hash",
                                        blocks: [.init(text: ([header] + rows).joined(separator: "\r\n"))])
            let id = UUID()
            let parts = KnowledgeChunker.chunks(from: doc, sourceID: id, tableFilename: file)
            #expect(parts.count > 2)
            var reconstructed = [String]()
            for part in parts {
                let lines = part.text.split(whereSeparator: \.isNewline).map(String.init)
                #expect(lines.first == header)
                #expect(lines.count <= 100)
                #expect(part.text.count <= 1200)
                let start = reconstructed.count + 2
                reconstructed += lines.dropFirst()
                let end = reconstructed.count + 1
                #expect(part.location.firstRow == start && part.location.lastRow == end)
                #expect(KnowledgeSearchLocation.label(part) == (start == end ? "Строка \(start)" : "Строки \(start)–\(end)"))
                #expect(try JSONDecoder().decode(KnowledgeLocation.self, from: JSONEncoder().encode(part.location)) == part.location)
            }
            #expect(rows == reconstructed)
            #expect(parts == KnowledgeChunker.chunks(from: doc, sourceID: id, tableFilename: file))
            #expect(parts.allSatisfy { $0.sourceID == id && $0.revision == "hash" })
            #expect(Set(parts.map(\.id)).count == parts.count)
            #expect(KnowledgeChunker.chunks(from: doc, sourceID: id, tableFilename: "note.txt")
                == KnowledgeChunker.chunks(from: doc, sourceID: id))
        }
    }

    @Test func tablePageFallbackDoesNotGuessTheHeaderOrLoseMultilineNotes() throws {
        let original = try JSONDecoder().decode(KnowledgeLocation.self, from: Data(#"{"page":3}"#.utf8))
        #expect(original.page == 3 && original.firstRow == nil)
        for body in ["Тариф,Цена\n\"разрыв\nстроки\",130", "Сирень,4275\nСирень Плюс,9999",
                     "Тариф,Цена\n" + String(repeating: "я", count: 1204) + ",687"] {
            let doc = ExtractedDocument(title: "Планы", contentHash: "hash", blocks: [.init(text: body)])
            let id = UUID()
            #expect(KnowledgeChunker.chunks(from: doc, sourceID: id, tableFilename: "plan.csv")
                    == KnowledgeChunker.chunks(from: doc, sourceID: id))
        }
    }

    @Test func unbrokenTextWithOverlapAlwaysAdvances() {
        let doc = ExtractedDocument(title: "x", contentHash: "hash", blocks: [.init(text: String(repeating: "a", count: 25))])
        let chunks = KnowledgeChunker.chunks(from: doc, sourceID: UUID(), maxCharacters: 10, overlap: 9)
        #expect(chunks.count == 16)
        #expect(chunks.last?.text.count == 10)
    }

    @Test func storedVectorsUseLittleEndianAndRejectBrokenIndexRows() throws {
        let model = EmbeddingIndexModel(id: "e5-test", dimensions: 3)
        // Signed, asymmetric known bytes. A round-trip alone cannot catch
        // simultaneous changes to the writer and reader byte order.
        let bytes = Data([0x9a, 0x99, 0x19, 0xbf, 0, 0, 0, 0, 0xcd, 0xcc, 0x4c, 0x3f])
        let expected = try KnowledgeVector(modelID: model.id, values: [-3, 0, 4])
        #expect(EmbeddingVectorBytes.encode(expected) == bytes)
        let framed = Data([99]) + bytes + Data([22])
        let sliced = framed.dropFirst().dropLast()
        #expect(try EmbeddingVectorBytes.decode(sliced, model: model) == expected)
        var failures = [Data(bytes.dropLast()), bytes + Data([0]), Data(repeating: 0, count: 12)]
        for bits: UInt32 in [0x40000000, 0x7f800000, 0x7fc00000] { // 2.0, +inf, NaN
            var little = bits.littleEndian
            let header = withUnsafeBytes(of: &little) { Data($0) }
            failures.append(header + bytes.dropFirst(4))
        }
        for damaged in failures {
            #expect(throws: EmbeddingIndexError.corruptIndex) {
                try EmbeddingVectorBytes.decode(damaged, model: model)
            }
        }
    }

    @Test func storedVectorPrecisionAndRankingMatchTheDoublePrecisionReference() throws {
        let model = EmbeddingIndexModel.e5Small
        let query = try KnowledgeVector(modelID: model.id, values: (0..<384).map { Float(sin(Double($0))) })
        for offset in [-3.0, -1.0, -0.0001, 0, 0.0001, 1.0, 3.0] {
            let values = (0..<384).map { Float(sin(Double($0) + offset)) }
            let unit = try KnowledgeVector(modelID: model.id, values: values)
            let encoded = EmbeddingVectorBytes.encode(unit)
            let decoded = try EmbeddingVectorBytes.decode(encoded, model: model)
            let norm = sqrt(unit.values.reduce(0.0) { $0 + Double($1) * Double($1) })
            let reference = unit.values.map { Float(Double($0) / norm) }
            #expect(decoded.values == reference)
            let score = zip(query.values, reference).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
            #expect(abs(try query.cosineSimilarity(to: decoded) - min(1, max(-1, score))) < 1e-12)
        }
    }

    @Test func vectorsAreNormalizedAndIncompatibleIndicesAreRejected() throws {
        let a = try KnowledgeVector(modelID: "e5@v1", values: [3, 4])
        let same = try KnowledgeVector(modelID: "e5@v1", values: [6, 8])
        #expect(abs(try a.cosineSimilarity(to: same) - 1) < 0.00001)
        #expect(throws: KnowledgeVectorError.incompatibleModels) {
            try a.cosineSimilarity(to: KnowledgeVector(modelID: "other", values: [3, 4]))
        }
        #expect(throws: KnowledgeVectorError.incompatibleDimensions) {
            try a.cosineSimilarity(to: KnowledgeVector(modelID: "e5@v1", values: [1, 2, 3]))
        }
        #expect(throws: KnowledgeVectorError.invalidVector) { try KnowledgeVector(modelID: "e5", values: [0, 0]) }
        #expect(throws: KnowledgeVectorError.invalidVector) { try KnowledgeVector(modelID: "e5", values: [.nan]) }
        let encoded = try JSONEncoder().encode(a)
        let decoded = try JSONDecoder().decode(KnowledgeVector.self, from: encoded)
        #expect(abs(try a.cosineSimilarity(to: decoded) - 1) < 0.00001)
    }
}
