import Foundation
import WorkspaceKit

extension WorkspaceSourceKind {
    nonisolated var sourceKind: EmbeddingSourceKind {
        switch self {
        case .document: .document
        case .meeting: .meeting
        }
    }
}

extension LibraryDocument {
    nonisolated var chatDocument: WorkspaceDocument {
        WorkspaceDocument(id: id, version: currentVersion.id, title: title, filename: currentVersion.originalName)
    }
}

/// The document selected by the user, its current revision and all other
/// projects owning it can change while the menu is open. Resolve only against
/// the active project's current catalogue. Opening a citation additionally
/// checks immutable file bytes through the same reader as search.
nonisolated struct WorkspaceKnowledgeAdapter: Sendable {
    let store: ProjectStore
    let search: KnowledgeSearchService
    let reader: KnowledgeSearchSourceReader
    let journal: ProjectMemoryHistoryService
    let transcripts: MeetingEmbeddingSnapshotReader

    init(store: ProjectStore, search: KnowledgeSearchService, meetingsRoot: URL, documentsRoot: URL) {
        self.store = store
        self.transcripts = MeetingEmbeddingSnapshotReader(root: meetingsRoot)
        self.search = search
        self.journal = .init(store: store, meetingsRoot: meetingsRoot, documentsRoot: documentsRoot)
        self.reader = KnowledgeSearchSourceReader(store: store, meetingsRoot: meetingsRoot, documentsRoot: documentsRoot)
    }

    func read(_ project: UUID, document: WorkspaceDocument) async throws -> [WorkspacePassage] {
        let scope = KnowledgeSearchScope.project(project)
        let catalogue = try await store.knowledgeSearchCatalog(scope: scope)
        guard let source = catalogue.sources.first(where: {
            $0.document?.id == document.version && $0.document?.documentID == document.id && $0.owners.contains(project)
        }), let stamp = try? await reader.identity(source),
              let first = try await store.chunks(for: document.version).first else { throw KnowledgeSearchError.sourceChanged }
        let hit = KnowledgeSearchHit(source: source, chunk: first, model: catalogue.model, scope: scope,
                                     matchedWords: false, matchedMeaning: false, fileStamp: stamp)
        try await store.validateKnowledgeSearchHit(hit)
        let content = try await reader.read(hit, includePDF: false)
        try Task.checkCancellation()
        try await store.validateKnowledgeSearchHit(hit)
        let pages = KnowledgeChunker.legacyTablePages(content.chunks, filename: source.document?.originalName)
        return content.chunks.inPageOrder.map { chunk in
            guard let page = pages[chunk.id] else { return Self.passage(chunk) }
            return WorkspacePassage(id: page.id, location: KnowledgeSearchLocation.label(page), text: page.text,
                original: .init(text: chunk.text, location: KnowledgeSearchLocation.label(chunk)))
        }
    }

    func lookup(_ project: UUID, query: String, question: String? = nil,
                kind: EmbeddingSourceKind? = nil) async throws -> WorkspaceMatches {
        try await lookup(scope: .project(project), owners: [project], query: query, question: question, kind: kind)
    }

    func lookup(_ projects: Set<UUID>, query: String, question: String? = nil,
                kind: EmbeddingSourceKind? = nil) async throws -> WorkspaceMatches {
        guard !projects.isEmpty else { return .init(entries: []) }
        return try await lookup(scope: .projects(projects), owners: projects, query: query, question: question, kind: kind)
    }

    private func lookup(scope: KnowledgeSearchScope, owners: Set<UUID>, query: String,
                        question: String?, kind: EmbeddingSourceKind?) async throws -> WorkspaceMatches {
        let response = try await search.search(query, scope: scope, semanticQuestion: question, kind: kind)
        let results: [WorkspaceMatch] = try response.hits.map { hit in
            guard hit.scope == scope,
                  let owner = hit.source.owners.intersection(owners).min(by: { $0.uuidString < $1.uuidString }) else {
                throw KnowledgeSearchError.scopeUnavailable
            }
            let origin: WorkspaceMatch.Source
            switch hit.source.key.kind {
            case .document:
                guard let version = hit.source.document else { throw KnowledgeSearchError.sourceChanged }
                origin = .document(.init(id: version.documentID, version: version.id, title: hit.source.title,
                                         filename: version.originalName))
            case .meeting:
                origin = .recording(id: hit.source.key.externalID, start: hit.chunk.location.startSeconds)
            }
            return WorkspaceMatch(source: origin, passage: Self.passage(hit.displayChunk), semantic: hit.matchedMeaning,
                                  ownerID: owner, semanticLead: hit.semanticLead,
                                  transcriptRevision: hit.source.key.kind == .meeting ? hit.fileStamp.map(WorkspaceMemory.lineDigest) : nil)
        }
        return WorkspaceMatches(entries: results, incomplete: response.limited || response.failedSources > 0,
                                comparedWindows: response.comparedWindows)
    }

    static func passage(_ chunk: KnowledgeChunk) -> WorkspacePassage {
        WorkspacePassage(id: chunk.id, location: KnowledgeSearchLocation.label(chunk), text: chunk.text)
    }

    /// Temporary chat attachments never acquire project membership merely by
    /// being asked about. Reuse the local extractor including on-device OCR.
    private static func localDocument(_ url: URL, excluding workspace: URL?) async throws -> ExtractedDocument {
        guard url.isFileURL, DocumentImporter.supportedExtensions.contains(url.pathExtension.lowercased()) else {
            throw DocumentExtractionError.unsupportedFormat(url.pathExtension)
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true else { throw DocumentImportError.unsafePath }
        let result = try await LocalDocumentExtractor().extract(from: url, excluding: workspace)
        try Task.checkCancellation()
        return result
    }

    static func extract(_ url: URL, excluding workspace: URL? = nil) async throws -> [WorkspacePassage] {
        let result = try await localDocument(url, excluding: workspace)
        return KnowledgeChunker.chunks(from: result, sourceID: UUID(), tableFilename: url.lastPathComponent).map(Self.passage)
    }

    static func folderText(_ url: URL, excluding workspace: URL? = nil) async throws -> String {
        let document = try await localDocument(url, excluding: workspace)
        // A watched file is chunked by the local chat. Concatenating overlapping
        // index blocks would repeat 160 characters per block in the preview.
        return document.blocks.map(\.text).joined(separator: "\n")
    }
}

extension DocumentLibrary {
    var chatIndex: [UUID: [WorkspaceDocument]] {
        guard error == nil else { return [:] }
        var map = [UUID: [WorkspaceDocument]]()
        for row in documents {
            for owner in row.projectIDs { map[owner, default: []].append(row.chatDocument) }
        }
        return map
    }

    static let chatKnowledge: WorkspaceKnowledge? = {
        guard let search = ProductionKnowledgeSearch.service else { return nil }
        let adapter = WorkspaceKnowledgeAdapter(store: ProjectLibrary.shared.store, search: search,
            meetingsRoot: AppPaths.meetingsRoot, documentsRoot: AppPaths.appSupport.appendingPathComponent("knowledge"))
        let history = DocumentLibrary.historyFile
        return WorkspaceKnowledge(
            read: { try await adapter.read($0, document: $1) },
            lookup: { try await adapter.lookup($0, query: $1.words, question: $1.question, kind: $1.material?.sourceKind) },
            extract: { try await WorkspaceKnowledgeAdapter.extract($0, excluding: history) },
            groupLookup: { try await adapter.lookup($0, query: $1.words, question: $1.question, kind: $1.material?.sourceKind) },
            generation: WorkspaceQuestionAdapter.production(search: search),
            agent: WorkspaceQuestionAdapter.agent(store: ProjectLibrary.shared.store),
            constance: WorkspaceConstance(read: { try Keychain.readChecked(account: $0) },
                                          write: { try Keychain.writeChecked($0, account: $1) }),
            memory: WorkspaceMemory(prepare: { try await adapter.prepareNote($0, source: $1) },
                                    currentRevision: { try await adapter.store.memoryPanelStamp() },
                                    read: { try await adapter.overview($0) }),
            folderText: { try await WorkspaceKnowledgeAdapter.folderText($0, excluding: history) },
            enqueue: { project, files in
                await DocumentLibrary.shared.queue.enqueue(urls: files, projectIDs: [project])
            })
    }()
}
