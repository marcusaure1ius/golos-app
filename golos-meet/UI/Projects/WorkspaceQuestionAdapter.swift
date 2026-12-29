import Foundation
import WorkspaceKit

/// Maps a host-owned immutable preview to the one chat. The snapshot, approval
/// and service are never shared between windows or concurrent conversations.
@MainActor enum WorkspaceQuestionAdapter {
    static func agent(store: ProjectStore) -> WorkspaceAgentService {
        WorkspaceAgentService(authorize: { project, selected in
            var recordings = Set<String>()
            var documents = [UUID: UUID]()
            for source in selected {
                switch source {
                case .recording(let id): recordings.insert(id)
                case .document(let doc):
                    if let old = documents[doc.id], old != doc.version { throw KnowledgeQuestionError.staleContext }
                    documents[doc.id] = doc.version
                }
            }
            let snapshot = try await store.agentCheckpoint(projectID: project, recordings: recordings, documents: documents)
            let owners = snapshot.projects.map { owner -> WorkspaceGeneration.Owner in
                let policy: WorkspaceGeneration.Owner.Policy = switch owner.cloudPolicy {
                case .localOnly: .denied
                case .askEveryTime: .ask
                case .allowSelectedContext: .allowed
                }
                return .init(id: owner.id, name: owner.name, policy: policy)
            }
            return .init(revision: snapshot.epoch, owners: owners)
        }, route: { UISettings.shared.chatRoute }, key: { try $0.storedKey() })
    }

    static func production(search: KnowledgeSearchService) -> WorkspaceGeneration {
        WorkspaceGeneration { turn in
            let route = UISettings.shared.chatRoute
            let service = KnowledgeQuestionService(store: ProjectLibrary.shared.store, search: search,
                meetingsRoot: AppPaths.meetingsRoot, documentsRoot: AppPaths.appSupport.appendingPathComponent("knowledge"),
                client: QuestionOpenRouterClient(server: route.endpoint), model: route.model, validateHost: {
                    try turn.validate()
                    guard UISettings.shared.chatRoute == route else {
                        throw KnowledgeQuestionError.staleContext
                    }
                })
            return try await prepare(turn, service: service, model: route.model, server: route.endpoint) { id, fallback in
                let projects = ProjectLibrary.shared
                return projects.project(id) == nil ? fallback : projects.displayName(for: id)
            }
        }
    }

    static func prepare(_ turn: WorkspaceGeneration.Request, service: KnowledgeQuestionService, model: String,
                        server: ModelEndpoint = .openRouter,
                        projectName: (UUID, String) -> String = { _, name in name }) async throws -> WorkspaceGeneration.Preview {
        try turn.validate()
        let selected: [KnowledgeQuestionOptions.Source] = turn.sources.map {
            switch $0 {
            case .recording(let id): .recording(id)
            case .document(let doc): .document(id: doc.id, version: doc.version)
            }
        }
        var passages: [KnowledgeQuestionOptions.Source: WorkspaceMemory.Source] = [:]
        for pin in turn.passages {
            let source: KnowledgeQuestionOptions.Source = switch pin {
            case .recording(let id, _, _, _): .recording(id)
            case .document(let doc, _): .document(id: doc.id, version: doc.version)
            }
            guard passages.updateValue(pin, forKey: source) == nil else { throw KnowledgeAnswerError.foreignContext }
        }
        let options = KnowledgeQuestionOptions(selected: selected, passages: passages, libraryProjects: turn.projects,
            direct: turn.direct, brief: turn.short, summarizeSelection: turn.summarize, literal: turn.literal,
            kind: turn.material?.sourceKind, focus: turn.evidenceFocus)
        let request = try await service.prepare(question: turn.question, projectID: turn.project,
                                                retrievalQuery: turn.retrieval, options: options)
        try turn.validate()
        let owners = request.checkpoint.projects.map { owner -> WorkspaceGeneration.Owner in
            let policy: WorkspaceGeneration.Owner.Policy = switch owner.cloudPolicy {
            case .localOnly: .denied
            case .askEveryTime: .ask
            case .allowSelectedContext: .allowed
            }
            return .init(id: owner.id, name: projectName(owner.id, owner.name), policy: policy)
        }
        let snippets = request.hits.enumerated().map { i, hit in
            var detail = KnowledgeSearchLocation.label(hit.chunk)
            if let imported = hit.source.document?.importedAt {
                detail += " · " + imported.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier: "ru_RU")))
            }
            if request.excerpts[i] != hit.chunk.text { detail += " · выдержка" }
            return WorkspaceGeneration.Snippet(id: "S\(i + 1)", title: hit.source.title,
                                                 body: request.excerpts[i], details: detail)
        }
        let selection: String
        if turn.direct {
            selection = "Только вопрос выше. Без истории чата, названий проектов и материалов."
        } else {
            let origin = turn.projects == nil
                ? "название проекта «\(request.checkpoint.projects.first(where: { $0.id == turn.project })?.name ?? "")»"
                : "общая метка «Выбранные проекты»"
            let limited = request.searchResponse.limited || request.hits.count < request.searchResponse.hits.count
            selection = "Вопрос, \(origin) и выделенные фрагменты с названием, местом, версией и датой импорта, если она есть."
                + (limited ? " Включена часть найденных материалов." : "")
        }
        return WorkspaceGeneration.Preview(id: request.id, owners: owners, provider: server.displayName + " · " + model,
                                           snippets: snippets, summary: selection, send: { approved in
            guard !request.denied, approved == request.approvalProjectIDs else { throw KnowledgeQuestionError.consentRequired }
            try turn.validate()
            let consent = try await service.approve(request)
            try turn.validate()
            let result: KnowledgeQuestionResult
            do { result = try await service.answer(request, consent: consent) }
            catch let error as LLMError {
                switch error {
                case .noAPIKey: throw WorkspaceProviderError.key
                case .http(let status, _): throw WorkspaceProviderError.http(status)
                default: throw WorkspaceProviderError.invalid
                }
            } catch is URLError { throw WorkspaceProviderError.network }
            try turn.validate()
            let citations = try result.answer.citations.map { citation -> WorkspaceGeneration.Reference in
                guard let number = Int(citation.label.dropFirst()), number > 0 else {
                    throw KnowledgeAnswerError.invalidCitation
                }
                let i = number - 1
                guard request.hits.indices.contains(i), request.excerpts.indices.contains(i) else {
                    throw KnowledgeAnswerError.invalidCitation
                }
                let hit = request.hits[i]
                guard hit.chunk.id == citation.chunkID, hit.chunk.revision == citation.revision else {
                    throw KnowledgeAnswerError.invalidCitation
                }
                let candidates = hit.source.owners.intersection(turn.projects ?? [turn.project])
                guard let owner = candidates.contains(turn.project) ? turn.project
                    : candidates.min(by: { $0.uuidString < $1.uuidString }) else { throw KnowledgeAnswerError.foreignContext }
                let source: WorkspaceMatch.Source
                switch hit.source.key.kind {
                case .meeting: source = .recording(id: hit.source.key.externalID, start: hit.chunk.location.startSeconds)
                case .document:
                    guard let doc = hit.source.document else { throw KnowledgeSearchError.sourceChanged }
                    source = .document(.init(id: doc.documentID, version: doc.id, title: hit.source.title, filename: doc.originalName))
                }
                return .init(label: citation.label, owner: owner,
                             match: .init(source: source, passage: WorkspaceKnowledgeAdapter.passage(hit.displayChunk),
                                          semantic: hit.matchedMeaning, excerpt: request.excerpts[i],
                                          transcriptRevision: hit.source.key.kind == .meeting ? hit.fileStamp.map(WorkspaceMemory.lineDigest) : nil))
            }
            return .init(text: result.answer.text, citations: citations, insufficient: result.answer.insufficientEvidence)
        }, cancel: { service.cancel() })
    }
}

nonisolated enum WorkspaceProviderError: LocalizedError, WorkspaceConnectionError {
    var requiresConnectionSettings: Bool {
        switch self {
        case .key, .http(401), .http(403): true
        default: false
        }
    }

    case key, http(Int), invalid, network
    var errorDescription: String? {
        switch self {
        case .key: "Добавь ключ API в настройках подключений. Запрос не отправлен."
        case .http(401), .http(403): "Сервер отклонил доступ. Проверь ключ и права на модель."
        case .http(402): "Недостаточно средств для этой модели."
        case .http(429): "Лимит запросов исчерпан. Повтори позже."
        case .http(let code): "Сервер не вернул ответ (код \(code)). Попробуй другую модель или повтори позже."
        case .network: "Нет связи с сервером. Проверь сеть или продолжи поиск на Mac."
        case .invalid: "Не удалось прочитать ответ модели. Попробуй повторить запрос."
        }
    }
}
