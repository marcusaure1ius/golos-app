import Foundation
import WorkspaceKit

nonisolated struct KnowledgeQuestionCheckpoint: Equatable, Sendable {
    let epoch: String
    let projects: [KnowledgeProject]
}

nonisolated struct KnowledgeQuestionOptions: Sendable {
    enum Source: Hashable, Sendable {
        case recording(String)
        case document(id: UUID, version: UUID)

        func matches(_ source: KnowledgeSearchSource) -> Bool {
            switch self {
            case let .recording(id): source.key.kind == .meeting && source.key.externalID == id
            case let .document(id, version): source.document?.documentID == id && source.document?.id == version
            }
        }
    }
    var selected: [Source] = []
    var passages: [Source: WorkspaceMemory.Source] = [:]
    var libraryProjects: Set<UUID>?
    var direct = false
    var brief = false
    var summarizeSelection = false
    var literal: String?
    var kind: EmbeddingSourceKind?
    var focus: WorkspaceEvidenceFocus?
}

/// Created only by the service; an approval can never authorize a caller's
/// replacement question/chunks/owners. No credentials or whole archive here.
nonisolated struct KnowledgeQuestionRequest: Identifiable, Sendable {
    let id: UUID
    let projectID: UUID
    let question: String
    let hits: [KnowledgeSearchHit]
    let checkpoint: KnowledgeQuestionCheckpoint
    let searchResponse: KnowledgeSearchResponse
    let excerpts: [String]
    let textCharacterCount: Int
    let options: KnowledgeQuestionOptions
    fileprivate init(id: UUID, projectID: UUID, question: String, hits: [KnowledgeSearchHit], excerpts: [String],
                     checkpoint: KnowledgeQuestionCheckpoint, searchResponse: KnowledgeSearchResponse,
                     options: KnowledgeQuestionOptions) {
        self.options = options
        self.id = id; self.projectID = projectID; self.question = question; self.hits = hits
        self.checkpoint = checkpoint; self.searchResponse = searchResponse
        self.excerpts = excerpts
        textCharacterCount = zip(hits, excerpts).reduce(0) { $0 + $1.1.count + $1.0.source.title.count }
    }
    var approvalProjectIDs: Set<UUID> {
        Set(checkpoint.projects.filter { $0.cloudPolicy == .askEveryTime }.map(\.id))
    }
    var denied: Bool { checkpoint.projects.contains { $0.cloudPolicy == .localOnly } }
}

nonisolated struct KnowledgeQuestionConsent: Sendable {
    fileprivate let id: UUID
    fileprivate let requestID: UUID
}

nonisolated struct KnowledgeQuestionResult: Sendable {
    let request: KnowledgeQuestionRequest
    let answer: KnowledgeAnswer
    fileprivate init(request: KnowledgeQuestionRequest, answer: KnowledgeAnswer) {
        self.request = request; self.answer = answer
    }
}

nonisolated enum KnowledgeQuestionError: Error, LocalizedError, Equatable {
    case superseded, staleContext, consentRequired, invalidConsent
    var errorDescription: String? {
        switch self {
        case .superseded: "Вопрос отменён или выбран другой запрос/проект."
        case .staleContext: "Контекст или разрешения изменились. Повторите поиск и проверьте выбранные материалы."
        case .consentRequired: "Для отправки выбранных фрагментов нужно разовое разрешение всех владельцев."
        case .invalidConsent: "Это разрешение не относится к текущему вопросу или уже использовано."
        }
    }
}

/// One instance per question UI session. Changing project/question must call
/// cancel() or prepare(). Every await is fenced; even an uncancellable provider
/// may not publish a reply into the next session. This service has no UI hooks,
/// Keychain access or implicit production paths.
@MainActor final class KnowledgeQuestionService {
    private let store: ProjectStore
    private let search: KnowledgeSearchService
    private let reader: KnowledgeSearchSourceReader
    private let generator: KnowledgeAnswerGenerator
    private let validateHost: @MainActor () throws -> Void
    private var currentID: UUID?
    private var pending: KnowledgeQuestionRequest?
    private var consent: KnowledgeQuestionConsent?

    init(store: ProjectStore, search: KnowledgeSearchService, meetingsRoot: URL, documentsRoot: URL,
         client: ChatCompleter, model: String, validateHost: @escaping @MainActor () throws -> Void = {}) {
        self.validateHost = validateHost
        self.store = store; self.search = search
        reader = KnowledgeSearchSourceReader(store: store, meetingsRoot: meetingsRoot, documentsRoot: documentsRoot)
        generator = .init(client: client, model: model)
    }

    func cancel() {
        currentID = nil; pending = nil; consent = nil
    }

    /// Uses the accepted search's 256-character / 20-word query contract. A
    /// longer answer question can supply a separate concise retrievalQuery.
    func prepare(question: String, projectID: UUID, retrievalQuery: String? = nil,
                 options: KnowledgeQuestionOptions = .init()) async throws -> KnowledgeQuestionRequest {
        cancel()
        let id = UUID(); currentID = id
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, question.count <= 4000 else { throw KnowledgeAnswerError.invalidQuestion }
        let before = try await store.questionCheckpoint(projectID: projectID, hits: [])
        try requireCurrent(id)
        let selector = QuestionExcerpt(question: question, query: retrievalQuery ?? question, literal: options.literal,
                                       summarize: options.summarizeSelection, focus: options.focus)
        guard Set(options.passages.keys).isSubset(of: options.selected) else { throw KnowledgeAnswerError.foreignContext }
        let response: KnowledgeSearchResponse
        if options.direct {
            guard options.selected.isEmpty, options.libraryProjects == nil else { throw KnowledgeAnswerError.foreignContext }
            response = .init(hits: [], semanticMessage: nil, comparedWindows: 0, pendingSources: 0, failedSources: 0, limited: false)
        } else if !options.selected.isEmpty {
            if let projects = options.libraryProjects, !projects.contains(projectID) { throw KnowledgeAnswerError.foreignContext }
            response = try await selectedHits(options.selected, passages: options.passages,
                                              projectID: projectID, libraryProjects: options.libraryProjects,
                                              selector: selector, requestID: id, summarize: selector.broad)
        } else {
            let scope = options.libraryProjects.map(KnowledgeSearchScope.projects) ?? .project(projectID)
            let found = try await search.search(retrievalQuery ?? question, scope: scope,
                                                semanticQuestion: question, kind: options.kind, excerpt: selector)
            if let projects = options.libraryProjects {
                guard projects.contains(projectID) else { throw KnowledgeAnswerError.foreignContext }
                let matching = found.hits.filter { !$0.source.owners.isDisjoint(with: projects) }
                response = .init(hits: matching, semanticMessage: found.semanticMessage, comparedWindows: found.comparedWindows,
                                 pendingSources: found.pendingSources,
                                 failedSources: found.failedSources, limited: found.limited)
            } else { response = found }
        }
        try requireCurrent(id)
        var hits: [KnowledgeSearchHit] = [], excerpts: [String] = [], characters = 0, omittedForSize = false
        for hit in response.hits {
            guard let excerpt = selector.excerpt(for: hit) else { continue }
            let count = excerpt.count + hit.source.title.count
            if hits.count < 12 && characters + count <= 16_000 {
                hits.append(hit)
                excerpts.append(excerpt)
                characters += count
            } else { omittedForSize = true }
        }
        guard options.direct || !hits.isEmpty else {
            throw omittedForSize ? KnowledgeAnswerError.contextTooLarge : KnowledgeAnswerError.noContext
        }
        guard options.selected.allSatisfy({ item in hits.contains { item.matches($0.source) } }) else {
            throw omittedForSize ? KnowledgeAnswerError.contextTooLarge : KnowledgeAnswerError.noContext
        }
        let checkpoint = try await store.questionCheckpoint(projectID: projectID, hits: hits,
                                                            libraryProjects: options.libraryProjects)
        guard before.epoch == checkpoint.epoch else { throw KnowledgeQuestionError.staleContext }
        let request = KnowledgeQuestionRequest(id: id, projectID: projectID, question: question,
                                               hits: hits, excerpts: excerpts, checkpoint: checkpoint, searchResponse: response, options: options)
        try await validate(request)
        pending = request
        return request
    }

    private func selectedHits(_ selections: [KnowledgeQuestionOptions.Source],
                              passages: [KnowledgeQuestionOptions.Source: WorkspaceMemory.Source], projectID: UUID,
                              libraryProjects: Set<UUID>?, selector: QuestionExcerpt, requestID: UUID, summarize: Bool) async throws -> KnowledgeSearchResponse {
        guard selections.count <= 12, Set(selections).count == selections.count else {
            throw KnowledgeAnswerError.contextTooLarge
        }
        let scope = libraryProjects.map(KnowledgeSearchScope.projects) ?? .project(projectID)
        var catalogue = try await store.knowledgeSearchCatalog(scope: scope)
        let missing = selections.filter { !catalogue.sources.contains(where: $0.matches) }
        if !missing.isEmpty {
            for selection in missing {
                try requireCurrent(requestID)
                guard case let .recording(id) = selection else { throw KnowledgeSearchError.sourceChanged }
                try await reader.prepareRecording(id, projects: libraryProjects ?? [projectID])
            }
            try requireCurrent(requestID)
            catalogue = try await store.knowledgeSearchCatalog(scope: scope)
        }
        var groups: [[KnowledgeSearchHit]] = []
        var limited = false
        for selection in selections {
            try requireCurrent(requestID)
            guard var entry = catalogue.sources.first(where: selection.matches) else { throw KnowledgeSearchError.sourceChanged }
            entry.title = await reader.title(entry)
            guard let owner = entry.owners.intersection(libraryProjects ?? [projectID]).first else { throw KnowledgeAnswerError.foreignContext }
            let chunks = try await store.selectedQuestionChunks(entry, projectID: owner)
            let allowed: Set<String>?
            if let pin = passages[selection] {
                let ids = try await reader.pinnedIDs(pin, in: entry)
                guard !ids.isEmpty, ids.isSubset(of: chunks.map(\.id)) else { throw KnowledgeSearchError.sourceChanged }
                allowed = ids
            } else { allowed = nil }
            guard !chunks.isEmpty else { throw KnowledgeAnswerError.noContext }
            let stamp = try await reader.identity(entry)
            let captioned = entry, model = catalogue.model
            let ranking = Task.detached(priority: .userInitiated) {
                let pages = KnowledgeChunker.legacyTablePages(chunks, filename: captioned.document?.originalName)
                var scored: [(Int, KnowledgeChunk)] = []
                for chunk in chunks {
                    try Task.checkCancellation()
                    if let allowed, !allowed.contains(chunk.id) { continue }
                    let score = summarize ? 1 : selector.score((pages[chunk.id] ?? chunk).text)
                    if score > 0 { scored.append((score, chunk)) }
                }
                scored.sort { $0.0 == $1.0 ? $0.1.ordinal < $1.1.ordinal : $0.0 > $1.0 }
                // Apply the same evidence check as the preview *before* taking
                // the first twelve. Many pages can share a header and words.
                var eligible: [KnowledgeSearchHit] = []
                for (_, chunk) in scored {
                    try Task.checkCancellation()
                    let hit = KnowledgeSearchHit(source: captioned, chunk: chunk, model: model, scope: scope,
                        matchedWords: true, matchedMeaning: false, fileStamp: stamp, tablePage: pages[chunk.id])
                    guard selector.excerpt(for: hit) != nil else { continue }
                    eligible.append(hit)
                    if eligible.count > 12 { break }
                }
                return eligible
            }
            let relevant = try await withTaskCancellationHandler { try await ranking.value } onCancel: { ranking.cancel() }
            guard !relevant.isEmpty else { throw KnowledgeAnswerError.noContext }
            if relevant.count > 12 { limited = true }
            groups.append(Array(relevant.prefix(12)))
        }
        var hits: [KnowledgeSearchHit] = []
        for index in 0..<12 {
            for group in groups where group.indices.contains(index) { hits.append(group[index]) }
        }
        return .init(hits: hits, semanticMessage: nil, comparedWindows: 0, pendingSources: 0, failedSources: 0, limited: limited || hits.count > 12)
    }

    /// Called by the explicit confirmation action for THIS immutable preview.
    /// Returning a token is not a persisted policy change.
    func approve(_ request: KnowledgeQuestionRequest) async throws -> KnowledgeQuestionConsent {
        guard pending?.id == request.id else { throw KnowledgeQuestionError.invalidConsent }
        try await validate(request)
        guard pending?.id == request.id else { throw KnowledgeQuestionError.invalidConsent }
        guard !request.denied else { throw KnowledgeAnswerError.cloudNotAllowed }
        let value = KnowledgeQuestionConsent(id: UUID(), requestID: request.id)
        consent = value
        return value
    }

    func answer(_ request: KnowledgeQuestionRequest, consent approval: KnowledgeQuestionConsent? = nil) async throws -> KnowledgeQuestionResult {
        try requireCurrent(request.id)
        guard pending?.id == request.id else { throw KnowledgeQuestionError.invalidConsent }
        // Consume BEFORE suspension, including failed/cancelled attempts. Retry
        // by preparing a new preview; the same token cannot authorize two calls.
        pending = nil
        let issued = consent; consent = nil
        guard !request.denied else { throw KnowledgeAnswerError.cloudNotAllowed }
        if let approval {
            guard approval.id == issued?.id, approval.requestID == request.id else { throw KnowledgeQuestionError.invalidConsent }
        } else if !request.approvalProjectIDs.isEmpty { throw KnowledgeQuestionError.consentRequired }
        try await validate(request)
        guard let project = request.checkpoint.projects.first(where: { $0.id == request.projectID }) else {
            throw KnowledgeAnswerError.cloudNotAllowed
        }
        if request.options.direct {
            guard request.hits.isEmpty, project.cloudPolicy.permitsGeneration(approvedForThisRequest: approval != nil)
            else { throw KnowledgeAnswerError.cloudNotAllowed }
            let answer = try await generator.direct(question: request.question, brief: request.options.brief,
                beforeSending: { [self] in try await self.validate(request) })
            try await validate(request)
            return .init(request: request, answer: answer)
        }
        let context = zip(request.hits, request.excerpts).map { hit, text in
            let original = hit.chunk
            let excerpt = KnowledgeChunk(id: original.id, sourceID: original.sourceID, revision: original.revision,
                                         ordinal: original.ordinal, text: text, location: original.location)
            return KnowledgeAnswerContext(sourceTitle: hit.source.title, chunk: excerpt, ownerProjectIDs: hit.source.owners,
                                          sourceRevision: hit.source.observation.revision, importedAt: hit.source.document?.importedAt)
        }
        let answer = try await generator.answer(question: request.question, project: project,
            context: context, projects: request.checkpoint.projects,
            approvedProjectIDs: approval == nil ? [] : request.approvalProjectIDs,
            libraryProjects: request.options.libraryProjects, brief: request.options.brief,
            beforeSending: { [self] in try await self.validate(request) })
        // Do not return source bytes or model text after revocation, a changed
        // source/model or a switch, even when the transport ignored cancellation.
        try await validate(request)
        return .init(request: request, answer: answer)
    }

    func openCitation(_ label: String, in result: KnowledgeQuestionResult) async throws -> KnowledgeSearchDestination {
        try requireCurrent(result.request.id)
        guard let citation = result.answer.citations.first(where: { $0.label == label }),
              let hit = result.request.hits.first(where: {
                  $0.chunk.id == citation.chunkID && $0.chunk.sourceID == citation.sourceID
                    && $0.chunk.revision == citation.revision && $0.source.observation.revision == citation.sourceRevision
                    && $0.chunk.location == citation.location
              }) else { throw KnowledgeAnswerError.invalidCitation }
        let destination = try await search.open(hit)
        try requireCurrent(result.request.id)
        return destination
    }

    private func requireCurrent(_ id: UUID) throws {
        try Task.checkCancellation()
        guard currentID == id else { throw KnowledgeQuestionError.superseded }
        try validateHost()
    }

    /// Local cutoff: file stamps + hashes/chunks are validated first, then ONE
    /// SQLite transaction compares source/model/owner/policy generations, then
    /// the session/cancellation fence, immediately before transport dispatch.
    /// Files, SQLite, actors and a remote server are NOT one atomic transaction.
    /// Mutations after this cutoff cannot recall bytes already sent. Retries run
    /// this gate again, and returned answers get the same postflight validation.
    private func validate(_ request: KnowledgeQuestionRequest) async throws {
        try requireCurrent(request.id)
        var checked: Set<EmbeddingSourceKey> = []
        for hit in request.hits where checked.insert(hit.source.key).inserted {
            _ = try await reader.read(hit, includePDF: false)
            try requireCurrent(request.id)
        }
        // Recheck earlier files after later asynchronous reads as well.
        for hit in request.hits {
            guard try await reader.identity(hit.source) == hit.fileStamp else { throw KnowledgeSearchError.sourceChanged }
            try requireCurrent(request.id)
        }
        let current = try await store.questionCheckpoint(projectID: request.projectID, hits: request.hits,
                                                         libraryProjects: request.options.libraryProjects)
        guard current == request.checkpoint else { throw KnowledgeQuestionError.staleContext }
        try requireCurrent(request.id)
    }
}
