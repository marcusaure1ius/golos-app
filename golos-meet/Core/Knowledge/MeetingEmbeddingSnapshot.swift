import Foundation
import CryptoKit
import WorkspaceKit

/// Reads transcript.json only. Audio and insights are never opened. The caller
/// supplies a root explicitly; production wiring is kept outside this reader.
actor MeetingEmbeddingSnapshotReader {
    private let root: URL

    // Remember only fingerprints of successfully decoded files. Every refresh
    // still checks the path and hashes the actual bytes, even on an mtime hit.
    private var verified = [String: String]()
    init(root: URL) { self.root = root }

    /// A citation addresses one chunk. The conversation opens the complete
    /// utterance. Preserve the correspondence even when timestamps coincide.
    nonisolated struct Located: Sendable {
        let snapshot: EmbeddingSourceSnapshot
        let lines: [ExtractedTextBlock]
        let participants: [String?]
        let lineIndices: [Int]
        /// The timestamp alone may be shared by several speakers. Bind the whole
        /// line first, then narrow it to a particular chunk for long utterances.
        func pinnedChunks(start: Double, digest: String, fragment: String?) throws -> [KnowledgeChunk] {
            guard start.isFinite, start >= 0, !digest.isEmpty else { throw KnowledgeSearchError.sourceChanged }
            let candidates = lines.indices.filter { index in
                let line = lines[index]
                guard let time = line.location.startSeconds, abs(time - start) < 0.0001 else { return false }
                return WorkspaceMemory.lineDigest(line.text) == digest
            }
            guard candidates.count == 1, let index = candidates.first else { throw KnowledgeSearchError.sourceChanged }
            let parts = snapshot.chunks.filter { chunk in
                lineIndices[chunk.ordinal] == index && (fragment == nil || chunk.id == fragment)
            }
            guard !parts.isEmpty else { throw KnowledgeSearchError.sourceChanged }
            return parts
        }

        func line(for chunk: KnowledgeChunk) -> Int? {
            guard lineIndices.indices.contains(chunk.ordinal),
                  snapshot.chunks[chunk.ordinal] == chunk else { return nil }
            return lineIndices[chunk.ordinal]
        }
    }

    func read(meetingID: String) throws -> EmbeddingSourceSnapshot {
        try readLocated(meetingID: meetingID).snapshot
    }

    func readLocated(meetingID: String) throws -> Located {
        try decode(meetingID: meetingID, source: load(meetingID: meetingID))
    }

    private struct Source {
        let data: Data
        let revision: String
    }

    private func load(meetingID: String) throws -> Source {
        guard !meetingID.isEmpty, ![".", ".."].contains(meetingID),
              !meetingID.contains("/"), !meetingID.contains("\0") else { throw EmbeddingIndexError.invalidSource }
        let folder = root.appendingPathComponent(meetingID, isDirectory: true)
        let file = folder.appendingPathComponent("transcript.json")
        for item in [root, folder, file] {
            guard (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                throw EmbeddingIndexError.invalidSource
            }
        }
        let size = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard size.isRegularFile == true, let count = size.fileSize, count > 0, count <= 50_000_000 else {
            throw EmbeddingIndexError.invalidTranscript
        }
        let data = try Data(contentsOf: file)
        guard data.count <= 50_000_000 else { throw EmbeddingIndexError.invalidTranscript }
        let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Source(data: data, revision: revision)
    }

    private func decode(meetingID: String, source: Source) throws -> Located {
        let revision = source.revision
        let transcript: IndexTranscript
        do { transcript = try JSONDecoder().decode(IndexTranscript.self, from: source.data) }
        catch { throw EmbeddingIndexError.invalidTranscript }
        guard transcript.meetingId == meetingID,
              transcript.segments.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }) else {
            throw EmbeddingIndexError.invalidTranscript
        }
        let key = EmbeddingSourceKey(kind: .meeting, externalID: meetingID)
        var participants: [String?] = []
        let blocks = transcript.segments.compactMap { segment -> ExtractedTextBlock? in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let name = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let name, !name.isEmpty, name.count <= 80, name.rangeOfCharacter(from: .controlCharacters) == nil {
                participants.append(Speaker(rawValue: name)?.displayName ?? name)
            } else { participants.append(nil) }
            return .init(text: text, location: .init(startSeconds: segment.start, endSeconds: segment.end))
        }
        let document = ExtractedDocument(title: meetingID, contentHash: revision, blocks: blocks)
        var origins = [Int]()
        let chunks = KnowledgeChunker.chunks(from: document, sourceID: key.chunkSourceID) { origins.append($0) }
        guard !chunks.isEmpty else { throw EmbeddingIndexError.invalidTranscript }
        return Located(snapshot: .init(key: key, revision: revision, chunks: chunks),
                       lines: blocks, participants: participants, lineIndices: origins)
    }

    /// Observe the catalog instance before reading the file. Fingerprints alone
    /// cannot fence ABA or delete/recreate; an absent source has a token too.
    @discardableResult
    func synchronize(meetingID: String, store: ProjectStore) async throws -> Bool {
        let key = EmbeddingSourceKey(kind: .meeting, externalID: meetingID)
        let expected = try await store.observeEmbeddingSource(key)
        do {
            let file = try load(meetingID: meetingID)
            if verified[meetingID] == file.revision, expected.revision == file.revision {
                // A concurrent replacement, including A → B → A, still loses
                // the compare-and-swap just like the full registration path.
                return try await store.observeEmbeddingSource(key) == expected
            }
            let snapshot = try decode(meetingID: meetingID, source: file).snapshot
            guard try await store.synchronizeMeetingEmbedding(snapshot, replacing: expected) else { return false }
            if verified.count >= 4096 { verified.removeAll(keepingCapacity: true) }
            verified[meetingID] = file.revision
            return true
        } catch {
            verified[meetingID] = nil
            // Invalid/missing new bytes must not leave the previous transcript
            // searchable. A delayed failed scan cannot remove a newer snapshot.
            try await store.invalidateMeetingEmbedding(key, replacing: expected)
            throw error
        }
    }

    private struct IndexTranscript: Decodable { let meetingId: String; let segments: [IndexSegment] }
    private struct IndexSegment: Decodable {
        let start: Double
        let end: Double
        let text: String
        let speaker: String?
        private enum Keys: CodingKey { case start, end, text, speaker }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            start = try container.decode(Double.self, forKey: .start)
            end = try container.decode(Double.self, forKey: .end)
            text = try container.decode(String.self, forKey: .text)
            speaker = try? container.decode(String.self, forKey: .speaker)
        }
    }
}
