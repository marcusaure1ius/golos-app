import Foundation
import CryptoKit
import WorkspaceKit
import Darwin

actor KnowledgeSearchSourceReader {
    private let store: ProjectStore
    private let meetings: MeetingEmbeddingSnapshotReader
    private let documents: DocumentImporter
    private let meetingsRoot: URL
    private let documentsRoot: URL

    init(store: ProjectStore, meetingsRoot: URL, documentsRoot: URL) {
        self.store = store
        self.meetingsRoot = meetingsRoot
        self.documentsRoot = documentsRoot
        meetings = MeetingEmbeddingSnapshotReader(root: meetingsRoot)
        documents = DocumentImporter(store: store, root: documentsRoot)
    }

    /// Match passage IDs against the local snapshot before relevance scoring.
    /// No adjacent line becomes eligible just because it has a stronger match.
    func pinnedIDs(_ pin: WorkspaceMemory.Source, in source: KnowledgeSearchSource) async throws -> Set<String> {
        switch pin {
        case let .document(doc, fragment):
            guard source.document?.documentID == doc.id, source.document?.id == doc.version, !fragment.isEmpty
            else { throw KnowledgeSearchError.sourceChanged }
            return [fragment]
        case let .recording(id, start, digest, fragment):
            guard source.key.kind == .meeting, source.key.externalID == id else { throw KnowledgeSearchError.sourceChanged }
            let located = try await meetings.readLocated(meetingID: id)
            guard located.snapshot.revision == source.observation.revision else { throw KnowledgeSearchError.sourceChanged }
            let parts = try located.pinnedChunks(start: start, digest: digest, fragment: fragment)
            return Set(parts.map(\.id))
        }
    }

    /// Read speakers from the exact cited revision, never from model output.
    func participants(in sources: [MemorySourceReference]) async throws -> [String: String] {
        var values = [String: String]()
        let meetingsOnly = sources.filter { $0.key.kind == .meeting }
        for (id, group) in Dictionary(grouping: meetingsOnly, by: { $0.key.externalID }) {
            try Task.checkCancellation()
            let located = try await meetings.readLocated(meetingID: id)
            for ref in group {
                guard located.snapshot.revision == ref.revision,
                      let line = located.line(for: ref.chunk) else { throw ProjectMemoryError.stale }
                if let speaker = located.participants[line] { values[ref.chunk.id] = speaker }
            }
        }
        return values
    }

    /// A user can select a just-finished call before the first background
    /// scan. Only build local text chunks for a meeting in the visible scope.
    /// Re-reading the catalogue, checkpoint and file identity after this
    /// suspension remains mandatory. This path never starts model inference.
    func prepareRecording(_ id: String, projects: Set<UUID>) async throws {
        try Task.checkCancellation()
        let checkpoint = try await store.summaryCheckpoint(meetingID: id)
        guard checkpoint.projects.contains(where: { projects.contains($0.id) }) else {
            throw KnowledgeSearchError.sourceChanged
        }
        do {
            try Task.checkCancellation()
            guard try await meetings.synchronize(meetingID: id, store: store) else {
                throw KnowledgeSearchError.sourceChanged
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw KnowledgeSearchError.sourceChanged }
    }

    func read(_ hit: KnowledgeSearchHit, includePDF: Bool) async throws -> (chunks: [KnowledgeChunk], pdf: Data?) {
        guard let stamp = hit.fileStamp, try await identity(hit.source) == stamp else { throw KnowledgeSearchError.sourceChanged }
        if hit.source.key.kind == .meeting {
            do {
                let snapshot = try await meetings.read(meetingID: hit.source.key.externalID)
                guard snapshot.revision == hit.source.observation.revision,
                      snapshot.chunks.contains(hit.chunk), try await identity(hit.source) == stamp else { throw KnowledgeSearchError.sourceChanged }
                return (snapshot.chunks, nil)
            } catch {
                // Invalidate stale searchable data using the same guarded reader
                // as indexing. Never publish the bytes of a failed read.
                _ = try? await meetings.synchronize(meetingID: hit.source.key.externalID, store: store)
                throw KnowledgeSearchError.sourceChanged
            }
        }
        guard let version = hit.source.document, version.id.uuidString == hit.source.observation.revision else { throw KnowledgeSearchError.sourceChanged }
        do {
            let file = try await documents.fileURL(for: version)
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                  size > 0, size <= LocalDocumentExtractor.maximumBytes else { throw KnowledgeSearchError.sourceChanged }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA256(), count = 0
            let capture = includePDF && URL(fileURLWithPath: version.relativePath).pathExtension.lowercased() == "pdf"
            var bytes = Data()
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                count += data.count
                guard count <= LocalDocumentExtractor.maximumBytes else { throw KnowledgeSearchError.sourceChanged }
                hasher.update(data: data)
                if capture { bytes.append(data) }
            }
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard hash == version.contentHash else { throw KnowledgeSearchError.sourceChanged }
            let chunks = try await store.chunks(for: version.id)
            guard chunks.contains(hit.chunk), try await identity(hit.source) == stamp else { throw KnowledgeSearchError.sourceChanged }
            return (chunks, capture ? bytes : nil)
        } catch is CancellationError { throw CancellationError() }
        catch { throw KnowledgeSearchError.sourceChanged }
    }

    /// inode/birth/ctime detects delete/recreate and in-place A→B→A even before
    /// FSEvents reconciliation. Hash validation still decides content identity.
    func identity(_ source: KnowledgeSearchSource) async throws -> String {
        let file: URL
        if source.key.kind == .document {
            guard let version = source.document else { throw KnowledgeSearchError.sourceChanged }
            file = try await documents.fileURL(for: version)
            let raw = documentsRoot.appendingPathComponent(version.relativePath)
            for item in [documentsRoot, documentsRoot.appendingPathComponent("documents"), raw.deletingLastPathComponent(), raw] {
                guard try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw KnowledgeSearchError.sourceChanged }
            }
        } else {
            return try Self.transcriptIdentity(source.key.externalID, in: meetingsRoot)
        }
        return try Self.identity(of: file)
    }

    /// The workspace rechecks this cheap revision after resolving all
    /// citations. It must describe the very same file as the search index.
    nonisolated static func transcriptIdentity(_ id: String, in meetingsRoot: URL) throws -> String {
        guard !id.isEmpty, ![".", ".."].contains(id), !id.contains("/"), !id.contains("\0") else { throw KnowledgeSearchError.sourceChanged }
        let folder = meetingsRoot.appendingPathComponent(id)
        for item in [meetingsRoot, folder] {
            guard try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw KnowledgeSearchError.sourceChanged }
        }
        return try identity(of: folder.appendingPathComponent("transcript.json"))
    }

    private nonisolated static func identity(of file: URL) throws -> String {
        var value = stat()
        guard lstat(file.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { throw KnowledgeSearchError.sourceChanged }
        return "\(value.st_dev):\(value.st_ino):\(value.st_birthtimespec.tv_sec):\(value.st_birthtimespec.tv_nsec):\(value.st_ctimespec.tv_sec):\(value.st_ctimespec.tv_nsec):\(value.st_mtimespec.tv_sec):\(value.st_mtimespec.tv_nsec):\(value.st_size)"
    }

    // Display-only. A meeting start is not proof of when a decision was made.
    func meetingStart(for reference: MemorySourceReference) -> Date? {
        let id = reference.key.externalID
        guard reference.key.kind == .meeting,
              (try? Self.transcriptIdentity(id, in: meetingsRoot)) == reference.fileStamp else { return nil }
        let url = meetingsRoot.appendingPathComponent(id).appendingPathComponent("meta.json")
        guard (try? Self.identity(of: url)) != nil,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 128_001), data.count <= 128_000,
              let meta = try? MeetingMeta.decoded(data), meta.id == id, meta.startedAt <= meta.endedAt,
              (try? Self.transcriptIdentity(id, in: meetingsRoot)) == reference.fileStamp else { return nil }
        return meta.startedAt
    }

    func title(_ source: KnowledgeSearchSource) -> String {
        guard source.key.kind == .meeting else { return source.title }
        let id = source.key.externalID
        guard !id.isEmpty, ![".", ".."].contains(id), !id.contains("/"), !id.contains("\0") else { return source.title }
        let file = meetingsRoot.appendingPathComponent(id).appendingPathComponent("meta.json")
        guard (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let handle = try? FileHandle(forReadingFrom: file) else { return source.title }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 128_001), data.count <= 128_000,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = json["title"] as? String, !title.isEmpty else { return source.title }
        return title
    }
}
