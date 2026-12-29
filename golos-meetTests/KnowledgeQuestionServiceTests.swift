import Foundation
import SQLite3
import Testing
@testable import WorkspaceKit
@testable import golos_meet

@MainActor private final class QuestionCompleterSpy: ChatCompleter {
    var calls = 0
    var messages: [ChatMessage] = []
    var reply = #"{"answer":"Релиз в ноябре [S1].","sources":["S1"],"insufficientEvidence":false}"#
    var failure: Error?
    var beforeGate: (() async throws -> Void)?
    var afterSend: (() async -> Void)?

    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
        try await dispatch(messages)
    }
    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?,
                              beforeSending: @escaping @Sendable () async throws -> Void) async throws -> String {
        try await gate(beforeSending)
        return try await dispatch(messages)
    }
    private func gate(_ check: @Sendable () async throws -> Void) async throws {
        try await beforeGate?()
        try await check()
    }
    private func dispatch(_ messages: [ChatMessage]) async throws -> String {
        calls += 1; self.messages = messages
        await afterSend?()
        if let failure { throw failure }
        return reply
    }
}

@MainActor private final class QuestionFixture {
    let root: URL
    let store: ProjectStore
    let importer: DocumentImporter
    let search: KnowledgeSearchService
    let spy = QuestionCompleterSpy()
    let service: KnowledgeQuestionService
    init(query: @escaping KnowledgeSearchService.QueryEmbedding = { _ in throw LocalIndexingError.missingModel }) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("question-service-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let meetings = root.appendingPathComponent("meetings"), documents = root.appendingPathComponent("copies")
        let scope = try #require(SQLiteFixtureScope.current)
        scope.register(root: root)
        store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
        scope.register(store: store)
        importer = DocumentImporter(store: store, root: documents)
        search = KnowledgeSearchService(store: store, meetingsRoot: meetings, documentsRoot: documents,
                                        queryEmbedding: query)
        service = KnowledgeQuestionService(store: store, search: search, meetingsRoot: meetings,
                                           documentsRoot: documents, client: spy, model: "synthetic-only")
        scope.onFinish { @MainActor [weak self] in self?.cleanup() }
    }
    func cleanup() {
        service.cancel()
        // Callback fixtures may capture self, including when an assertion throws.
        spy.beforeGate = nil; spy.afterSend = nil
        SQLiteFixtureScope.current?.note("question-cancel-and-callback-release")
    }
    func project(_ name: String = "Проект", policy: ProjectCloudPolicy = .askEveryTime) async throws -> KnowledgeProject {
        let p = try await store.createProject(name: name)
        try await store.setCloudPolicy(policy, for: p.id)
        return p
    }
    @discardableResult func document(_ text: String = "Релиз в ноябре", owners: Set<UUID>, target: UUID? = nil) async throws -> UUID {
        let file = root.appendingPathComponent("\(UUID()).txt")
        try Data(text.utf8).write(to: file)
        return try await importer.importFile(id: UUID(), url: file, projectIDs: owners, targetID: target) { _ in }.documentID
    }
    func sql(_ statement: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("knowledge.sqlite").path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        let connection = UUID(), scope = SQLiteFixtureScope.current
        scope?.observe(.opened(connection, root.appendingPathComponent("knowledge.sqlite")))
        defer { let result = sqlite3_close(db); scope?.observe(.closed(connection, result)) }
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
}

@MainActor @Suite(SQLiteFixtureTrait()) struct KnowledgeQuestionServiceTests {
    @Test func agentCheckpointPinsOwnersVersionsAndReassignment() async throws {
        let f = try QuestionFixture()
        defer { f.cleanup() }
        let a = try await f.project("A"), b = try await f.project("B", policy: .localOnly)
        let c = try await f.project("C")
        let id = try await f.document(owners: [a.id, b.id])
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        try await f.store.assignMeeting("demo-call", to: [a.id, c.id])
        let snapshot = try await f.store.agentCheckpoint(projectID: a.id, recordings: ["demo-call"], documents: [id: version])
        #expect(Set(snapshot.projects.map(\.id)) == [a.id, b.id, c.id])
        let service = WorkspaceQuestionAdapter.agent(store: f.store)
        let selection: Set<WorkspaceGeneration.Source> = [
            .document(.init(id: id, version: version, title: "Бриф", filename: "brief.txt")), .recording("demo-call")
        ]
        let access = try await service.authorize(a.id, selection)
        #expect(access.owners.first(where: { $0.id == b.id })?.policy == .denied)
        await #expect(throws: KnowledgeQuestionError.staleContext) {
            try await f.store.agentCheckpoint(projectID: c.id, recordings: [], documents: [id: version])
        }
        await #expect(throws: KnowledgeQuestionError.staleContext) {
            try await f.store.agentCheckpoint(projectID: b.id, recordings: ["demo-call"], documents: [:])
        }
        try await f.store.setCloudPolicy(.askEveryTime, for: b.id)
        try await f.store.setCloudPolicy(.localOnly, for: b.id)
        let after = try await service.authorize(a.id, selection)
        #expect(!access.same(as: after))
        try await f.store.assignMeeting("demo-call", to: [b.id])
        await #expect(throws: KnowledgeQuestionError.staleContext) { try await service.authorize(a.id, selection) }
        _ = try await f.document("Новая версия", owners: [a.id, b.id], target: id)
        await #expect(throws: KnowledgeQuestionError.staleContext) {
            try await f.store.agentCheckpoint(projectID: a.id, recordings: [], documents: [id: version])
        }
        #expect(f.spy.calls == 0)
    }

    @Test func pinnedLineAndParagraphLimitBothPreviewAndActualPayload() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let text = "Релиз в ноябре. " + String(repeating: "Пояснения к плану. ", count: 104)
          + "\nРелиз в августе, код ЗАПРЕТНЫЙ-ФАЙЛ."
        let docID = try await f.document(text, owners: [a.id])
        let entries = try await f.store.knowledgeSearchCatalog(scope: .project(a.id))
        let item = try #require(entries.sources.first { $0.document?.documentID == docID })
        let version = try #require(item.document?.id)
        let file = WorkspaceDocument(id: docID, version: version, title: "План", filename: "plan.txt")
        let parts = try await f.store.selectedQuestionChunks(item, projectID: a.id)
        let first = try #require(parts.first)
        #expect(!first.text.contains("ЗАПРЕТНЫЙ") && parts.contains { $0.text.contains("ЗАПРЕТНЫЙ-ФАЙЛ") })

        let line = "Релиз согласован в ноябре."
        let folder = f.root.appendingPathComponent("meetings/ops")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try JSONSerialization.data(withJSONObject: ["meetingId": "ops", "segments": [
            ["start": 5, "end": 10, "text": "Релиз в июле, код ЗАПРЕТНЫЙ-ЗВОНОК."],
            ["start": 5, "end": 10, "text": line]]])
        try bytes.write(to: folder.appendingPathComponent("transcript.json"))
        try await f.store.assignMeeting("ops", to: [a.id])
        func turn(_ pins: [WorkspaceMemory.Source]) -> WorkspaceGeneration.Request {
            WorkspaceGeneration.Request(question: "Когда релиз?", retrieval: "релиз", project: a.id, projects: nil,
                sources: [.document(file), .recording("ops")], direct: false, short: false,
                summarize: true, passages: pins, validate: {})
        }
        let ref = WorkspaceMemory.Source.recording(id: "ops", start: 5, lineDigest: WorkspaceMemory.lineDigest(line))
        let doc = WorkspaceMemory.Source.document(file, fragment: first.id)
        // Control: both of the tempting but forbidden snippets really do match.
        let all = try await WorkspaceQuestionAdapter.prepare(turn([]), service: f.service, model: "test")
        let whole = all.snippets.map(\.body).joined()
        #expect(whole.contains("ЗАПРЕТНЫЙ-ЗВОНОК") && whole.contains("ЗАПРЕТНЫЙ-ФАЙЛ"))
        all.cancel()
        let card = try await WorkspaceQuestionAdapter.prepare(turn([doc, ref]), service: f.service, model: "test")
        let shown = card.snippets.map(\.body).joined()
        #expect(card.snippets.count == 2 && shown.contains(line) && shown.contains("Релиз в ноябре"))
        #expect(!shown.contains("ЗАПРЕТНЫЙ"))
        _ = try await card.send([a.id])
        let sent = try #require(f.spy.messages.last?.content)
        #expect(sent.contains(line) && sent.contains("Релиз в ноябре") && !sent.contains("ЗАПРЕТНЫЙ"))
        for stale: WorkspaceMemory.Source in [
            .document(file, fragment: "absent"), .recording(id: "ops", start: 5, lineDigest: "stale"),
            .recording(id: "ops", start: 5, lineDigest: WorkspaceMemory.lineDigest(line), fragment: first.id)
        ] {
            await #expect(throws: KnowledgeSearchError.sourceChanged) {
                try await WorkspaceQuestionAdapter.prepare(turn([stale]), service: f.service, model: "test")
            }
        }
        #expect(f.spy.calls == 1)
    }

    @Test func chatPreviewValidatesForeignOwnerAndConsumesPermitOnlyOnce() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("A"), b = try await f.project("B")
        _ = try await f.document("Релиз в ноябре", owners: [a.id, b.id])
        let turn = WorkspaceGeneration.Request(question: "Когда релиз?", retrieval: "релиз", project: a.id,
            projects: nil, sources: [], direct: false, short: false, validate: {})
        let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
        #expect(Set(card.owners.map(\.id)) == [a.id, b.id])
        #expect(f.spy.calls == 0)
        await #expect(throws: KnowledgeQuestionError.consentRequired) { try await card.send([a.id]) }
        #expect(f.spy.calls == 0)
        _ = try await card.send([a.id, b.id])
        #expect(f.spy.calls == 1)
        await #expect(throws: KnowledgeQuestionError.invalidConsent) { try await card.send([a.id, b.id]) }
        #expect(f.spy.calls == 1)
    }

    @Test func sourceTypeConstrainsTheExactPreviewAndTheRequestBeforeConsent() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("Отгрузки")
        _ = try await f.document("Номер пропуска на разгрузку — 47Б.", owners: [a.id])
        let root = f.root.appendingPathComponent("meetings")
        let folder = root.appendingPathComponent("dispatch")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try JSONSerialization.data(withJSONObject: ["meetingId": "dispatch", "segments": [
            ["start": 5, "end": 16, "text": "Номер пропуска на разгрузку — 76А."]]])
        try bytes.write(to: folder.appendingPathComponent("transcript.json"))
        _ = try await MeetingEmbeddingSnapshotReader(root: root).synchronize(meetingID: "dispatch", store: f.store)
        try await f.store.assignMeeting("dispatch", to: [a.id])
        for (n, probe) in [
            ("Какой номер пропуска на разгрузку в файле?", "47Б", "76А"),
            ("Какой номер пропуска на разгрузку назвали на встрече?", "76А", "47Б")
        ].enumerated() {
            let turn = WorkspaceGeneration.Request(question: probe.0, retrieval: "номер пропуск разгрузк",
                project: a.id, projects: nil, sources: [], direct: false, short: false, validate: {})
            let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
            #expect(f.spy.calls == n)
            let preview = card.snippets.map(\.body).joined()
            #expect(card.snippets.count == 1 && preview.contains(probe.1) && !preview.contains(probe.2))
            _ = try await card.send([a.id])
            let sent = try #require(f.spy.messages.last?.content)
            #expect(f.spy.calls == n + 1 && sent.contains(probe.1) && !sent.contains(probe.2))
        }
    }

    @Test func unrelatedFactsAreExcludedBeforePreparingPaymentAndAssignmentQuestions() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("Подряд")
        _ = try await f.document("Договор истекает 1 мая. Платёж поступит до 23 апреля. Проверить пропуска. Мария сверит остатки. Антон проверит расчёт на выборке к пятнице.", owners: [a.id])
        for (question, retrieval) in [
            ("Сколько денег поступит до 23 апреля?", "23 апрел рубл"),
            ("Кому поручили проверить пропуска?", "проверить пропуск")
        ] {
            await #expect(throws: KnowledgeAnswerError.noContext) {
                _ = try await f.service.prepare(question: question, projectID: a.id, retrievalQuery: retrieval)
            }
        }
        let turn = WorkspaceGeneration.Request(question: "До какого числа перечислят деньги по договору?",
            retrieval: "договор оплат платеж перечисл", project: a.id, projects: nil, sources: [],
            direct: false, short: false, validate: {})
        let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
        #expect(card.snippets.map(\.body) == ["Платёж поступит до 23 апреля."])
        #expect(f.spy.calls == 0)
        _ = try await card.send([a.id])
        let sent = try #require(f.spy.messages.last?.content)
        #expect(sent.contains("23 апреля") && !sent.contains("1 мая") && !sent.contains("Мария"))
    }

    @Test func titleOfSelectedFileIsNotAnIntentAndPreparingAnEstimateIsNotPreparingDocuments() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Платежи.txt")
        let text = "Договор аренды заканчивается 18 марта. Мария подготовит документы к пятнице. Аркадий подготовит смету к пятнице."
        try Data(text.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id]) { _ in }.documentID
        let doc = try #require(try await f.store.documents().first(where: { $0.id == id }))
        let reference = WorkspaceDocument(id: id, version: doc.currentVersion.id, title: "Платежи", filename: file.lastPathComponent)
        for (question, retrieval, expected) in [
            ("Когда заканчивается договор аренды в файле «Платежи.txt»?", "заканчивается договор аренд", "Договор аренды заканчивается 18 марта."),
            ("Кто подготовит документы к пятнице?", "подготовит документ пятниц", "Мария подготовит документы к пятнице.")
        ] {
            let turn = WorkspaceGeneration.Request(question: question, retrieval: retrieval, project: a.id,
                projects: nil, sources: [.document(reference)], direct: false, short: false, validate: {})
            let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
            #expect(card.snippets.map(\.body) == [expected])
            let response = try await card.send([a.id])
            let link = try #require(response.citations.first?.match)
            let highlighted = try #require(link.highlight?.range(in: link.passage.text))
            #expect(String(link.passage.text[highlighted]) == expected)
            let sent = try #require(f.spy.messages.last?.content)
            #expect(sent.contains(expected) && !sent.contains("Аркадий"))
        }
    }

    @Test func selectedRecordingUsesItsCurrentTranscriptBeforeTheFirstBackgroundScan() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("Метро")
        let b = try await f.project("Озеро")
        let root = f.root.appendingPathComponent("meetings")
        let folder = root.appendingPathComponent("pending")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = try JSONSerialization.data(withJSONObject: ["meetingId": "pending", "segments": [
            ["start": 5, "end": 16, "text": "Проверяем связь."],
            ["start": 87, "end": 92, "text": "Решили продлить пилот до ноября."]
        ]])
        try bytes.write(to: folder.appendingPathComponent("transcript.json"))
        try await f.store.assignMeeting("pending", to: [b.id])
        let selection = KnowledgeQuestionOptions(selected: [.recording("pending")])
        let question = "Что решили на встрече?"
        await #expect(throws: KnowledgeSearchError.sourceChanged) {
            _ = try await f.service.prepare(question: question, projectID: a.id, retrievalQuery: "решил", options: selection)
        }
        #expect(try await f.store.knowledgeSearchCatalog(scope: .project(b.id)).sources.isEmpty)
        let result = try await f.service.prepare(question: question, projectID: b.id, retrievalQuery: "решил", options: selection)
        #expect(result.excerpts == ["Решили продлить пилот до ноября."])
        #expect(result.hits.first?.chunk.location.startSeconds == 87)
        #expect(f.spy.calls == 0)
        try await f.store.assignMeeting("pending", to: [a.id])
        await #expect(throws: (any Error).self) { _ = try await f.service.approve(result) }
        #expect(f.spy.calls == 0)
    }

    @Test func onlyAuthenticationIssuesRouteToConnectionSettings() {
        #expect(WorkspaceProviderError.key.requiresConnectionSettings)
        #expect(WorkspaceProviderError.http(401).requiresConnectionSettings)
        #expect(WorkspaceProviderError.http(403).requiresConnectionSettings)
        for failure in [WorkspaceProviderError.invalid, .network, .http(429), .http(500)] {
            #expect(!failure.requiresConnectionSettings)
        }
    }

    @Test func decisionOnTheThirteenthLineBeatsUnrelatedEarlySpeakers() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("Сезон")
        let root = f.root.appendingPathComponent("meetings")
        let folder = root.appendingPathComponent("results")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines: [[String: Any]] = (0..<13).map { index in
            ["start": index * 6, "end": index * 6 + 5,
             "text": index == 12 ? "Решили проверить путь до порта." : "Проверяем звук канала \(index)."]
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["meetingId": "results", "segments": lines])
        try bytes.write(to: folder.appendingPathComponent("transcript.json"))
        _ = try await MeetingEmbeddingSnapshotReader(root: root).synchronize(meetingID: "results", store: f.store)
        try await f.store.assignMeeting("results", to: [a.id])
        let turn = WorkspaceGeneration.Request(question: "Что решили на встрече «Итоги конференции»?",
            retrieval: "решил договор согласова утверд", project: a.id, projects: nil, sources: [.recording("results")],
            direct: false, short: false, validate: {})
        let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
        #expect(card.snippets.map(\.body) == ["Решили проверить путь до порта."])
        #expect(f.spy.calls == 0)
        _ = try await card.send([a.id])
        let sent = try #require(f.spy.messages.last?.content)
        #expect(sent.contains("путь до порта") && !sent.contains("звук канала"))
    }

    @Test func quotedCodeNeverSendsSimilarNumberFromSameParagraph() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("Путь")
        _ = try await f.document("Код УТ-9120 от склада. Код УТ-912 от офиса.", owners: [a.id])
        let turn = WorkspaceGeneration.Request(question: "Где нужен код «УТ-912»?", retrieval: "ут 912",
            project: a.id, projects: nil, sources: [], direct: false, short: false, literal: "ут-912", validate: {})
        let card = try await WorkspaceQuestionAdapter.prepare(turn, service: f.service, model: "test")
        #expect(f.spy.calls == 0 && card.snippets.map(\.body) == ["Код УТ-912 от офиса."])
        _ = try await card.send([a.id])
        let content = try #require(f.spy.messages.last?.content)
        #expect(content.contains("офиса") && !content.contains("склада") && !content.contains("9120"))
    }

    @Test func exactNameAndPunctuationConstrainTheWholePreviewEvenForFollowUps() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Цены.csv")
        let body = "Тариф,Цена\nСирень Плюс,9900\nСирень,4275\nСиреневый,6900\nS+,8500\nS,2500\nК+,8490\nК,3100"
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id]) { _ in }.documentID
        _ = try await f.document("Мария подготовит документы к пятнице. К среде оплатят 8700 рублей.", owners: [a.id])
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        for scope in [KnowledgeQuestionOptions(), .init(selected: [.document(id: id, version: version)])] {
            var misclassified = scope
            misclassified.summarizeSelection = true
            for (q, row) in [("А Сирень?", "Сирень,4275"), ("Сколько будет стоить тариф Сирень?", "Сирень,4275"),
                             ("Сколько стоит тариф S?", "S,2500"), ("А S+?", "S+,8500"), ("А S?", "S,2500"),
                             ("А К+?", "К+,8490"), ("Сколько стоит тариф К?", "К,3100")] {
                let result = try await f.service.prepare(question: q, projectID: a.id,
                    retrievalQuery: LocalQuestion(q).lookupText, options: scope)
                #expect(result.excerpts == ["Тариф,Цена\n" + row], "Question \(q)")
                #expect(result.hits.allSatisfy { $0.source.document?.originalName == "Цены.csv" })
                let broad = try await f.service.prepare(question: q, projectID: a.id,
                    retrievalQuery: LocalQuestion(q).lookupText, options: misclassified)
                #expect(broad.excerpts == result.excerpts)
            }
        }
        #expect(f.spy.calls == 0)
    }

    @Test func paymentContextRestrictsThePreviewAcrossSourcesAndAdjacentSentences() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let contract = f.root.appendingPathComponent("Договор.txt")
        try Data("Оплата поступит 10 января.".utf8).write(to: contract)
        _ = try await f.importer.importFile(id: UUID(), url: contract, projectIDs: [a.id]) { _ in }
        _ = try await f.document("Оплата за груз поступит 14 июля. Оплата за монтаж поступит 17 августа. Оплата за доставку мебели поступит 15 марта.", owners: [a.id])
        for (purpose, date) in [("за груз", "14 июля"), ("за монтаж", "17 августа"), ("по договору", "10 января")] {
            let question = "Когда поступит оплата \(purpose)?"
            let preview = try await f.service.prepare(question: question, projectID: a.id,
                retrievalQuery: LocalQuestion(question).lookupText)
            #expect(preview.excerpts.count == 1)
            let text = preview.excerpts.joined()
            #expect(text.contains(date))
            for other in ["14 июля", "17 августа", "10 января"] where other != date {
                #expect(!text.contains(other))
            }
        }
        for absent in ["Когда поступит оплата за ремонт?", "Когда поступит оплата за доставку станков?"] {
            await #expect(throws: KnowledgeAnswerError.noContext) {
                try await f.service.prepare(question: absent, projectID: a.id, retrievalQuery: LocalQuestion(absent).lookupText)
            }
        }
        #expect(f.spy.calls == 0)
    }

    @Test func earlierCSVPagesRemainSearchableWithoutRewritingCitationsOrMemory() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let id = UUID(), version = UUID(), attempt = UUID()
        let url = f.root.appendingPathComponent("Ранний каталог.csv")
        let header = "Тариф;Цена"
        let rows = (1...180).map { "Вариант \($0);\(5000 + $0)" }
            + ["Цикламен Плюс;9000", "Цикламен;7200", "Лаванда;5800"]
        let data = Data(([header] + rows).joined(separator: "\r\n").utf8)
        try data.write(to: url)
        let root = f.root.appendingPathComponent("copies")
        let path = "documents/\(version.uuidString)/original.csv"
        let copy = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: copy)
        let document = try await LocalDocumentExtractor().extract(from: url)
        // Force the old plain-text layout with 160 characters of overlap.
        let old = KnowledgeChunker.chunks(from: document, sourceID: id)
        let saved = DocumentVersion(id: version, documentID: id, contentHash: document.contentHash,
            relativePath: path, originalName: url.lastPathComponent, importedAt: Date(), warnings: [], chunkCount: old.count)
        try await f.store.startImport(id: attempt, filename: url.lastPathComponent, targetID: nil)
        _ = try await f.store.commitImport(attemptID: attempt, documentID: id, targetID: nil, projectIDs: [a.id],
                                         extracted: document, version: saved, chunks: old)
        let key = EmbeddingSourceKey(kind: .document, externalID: id.uuidString)
        let generation = try await f.store.observeEmbeddingSource(key)
        let adapter = WorkspaceKnowledgeAdapter(store: f.store, search: f.search, meetingsRoot: f.root.appendingPathComponent("meetings"),
                                                documentsRoot: root)
        let ref = WorkspaceDocument(id: id, version: version, title: document.title, filename: saved.originalName)
        for reimport in [false, true] {
            if reimport {
                let result = try await f.importer.importFile(id: UUID(), url: url, projectIDs: [a.id]) { _ in }
                #expect(result.reused && result.documentID == id)
            }
            let view = try await adapter.read(a.id, document: ref)
            #expect(view.map(\.id) == old.map(\.id))
            #expect(view.allSatisfy { $0.text.hasPrefix(header) })
            let lines = view.flatMap { $0.text.split(whereSeparator: \.isNewline).dropFirst().map(String.init) }
            #expect(lines.count == rows.count)
            #expect(Bool(lines == rows))
            let question = "Сколько стоит тариф Цикламен?"
            let query = try #require(LocalQuestion(question).lookupText)
            let matches = try await adapter.lookup(a.id, query: query, question: question)
            #expect(matches.entries.contains { $0.passage.text.hasPrefix(header) && $0.passage.text.contains("Цикламен;7200") })
            for options in [KnowledgeQuestionOptions(selected: [.document(id: id, version: version)]), .init()] {
                let request = try await f.service.prepare(question: question, projectID: a.id, retrievalQuery: query, options: options)
                #expect(request.excerpts == [header + "\nЦикламен;7200"])
                #expect(request.hits.count == 1 && request.hits.allSatisfy { old.contains($0.chunk) })
            }
        }
        #expect(try await f.store.observeEmbeddingSource(key) == generation)
        #expect(try await f.store.chunks(for: version) == old)
        #expect(f.spy.calls == 0)
    }

    @Test func filterPriceAndNameBeforeTruncatingTheCandidatePages() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Планы.csv")
        let header = "Тариф,Стоимость в рублях"
        let body = ([header, "Вариант 3800,8800", "Клевер,3800"] +
            (1...1200).map { "Сирень Плюс \($0),9990" } + ["Сирень,4275"]).joined(separator: "\n")
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id]) { _ in }.documentID
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        #expect(try await f.store.chunks(for: version).count > 12)
        for options in [KnowledgeQuestionOptions(selected: [.document(id: id, version: version)]), .init()] {
            for (question, row) in [("Как называется тариф за 3800 рублей?", "Клевер,3800"),
                                    ("Сколько стоит тариф Сирень?", "Сирень,4275")] {
                do {
                    let request = try await f.service.prepare(question: question, projectID: a.id,
                        retrievalQuery: LocalQuestion(question).lookupText, options: options)
                    #expect(request.excerpts == [header + "\n" + row])
                } catch { Issue.record("Missing \(row), selected \(!options.selected.isEmpty): \(error)") }
            }
        }
        #expect(f.spy.calls == 0)
    }

    @Test func cloudPreviewOnlyIncludesRowsInTheRequestedCurrency() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let owner = try await f.project()
        let file = f.root.appendingPathComponent("Валюты.csv")
        let header = "Тариф,Цена,Валюта"
        let body = header + "\nЛотос,3800,USD\nКлевер,3800,RUB\nИрис,3800,EUR"
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [owner.id]) { _ in }.documentID
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        for options in [KnowledgeQuestionOptions(), .init(selected: [.document(id: id, version: version)])] {
            for (unit, row) in [("рублей", "Клевер,3800,RUB"), ("евро", "Ирис,3800,EUR"), ("долларов", "Лотос,3800,USD")] {
                let question = "Как называется тариф за 3800 \(unit)?"
                let request = try await f.service.prepare(question: question, projectID: owner.id,
                    retrievalQuery: LocalQuestion(question).lookupText, options: options)
                #expect(request.excerpts == [header + "\n" + row])
            }
        }
        #expect(f.spy.calls == 0)
    }

    @Test func priceAfterTheFirstChunkUsesTheActualHeaderWithoutNeighbouringPrices() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Каталог.csv")
        let header = "Тариф;Цена"
        let rows = (1...145).map { "Вариант \($0);\(5000 + $0)" }
            + ["Цикламен Плюс;9000", "Цикламен;7200", "Лаванда;5800"]
        let body = ([header] + rows).joined(separator: "\r\n")
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id]) { _ in }.documentID
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        let question = "Сколько рублей стоит тариф Цикламен?"
        for scope in [KnowledgeQuestionOptions(), .init(selected: [.document(id: id, version: version)])] {
            let request = try await f.service.prepare(question: question, projectID: a.id,
                retrievalQuery: LocalQuestion(question).lookupText, options: scope)
            #expect(request.hits.count == 1)
            #expect((request.hits.first?.chunk.ordinal ?? 0) > 0)
            #expect(request.excerpts == [header + "\nЦикламен;7200"])
            #expect(f.spy.calls == 0)
        }
    }

    @Test func shortPlanNamesDoNotExposeAllPricesAndAnUpgradeDoesNotReplaceTheBaseRate() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Тарифы.csv")
        let body = "Тариф,Цена\nСирень Плюс,9900\nСирень,4275\nS,2500"
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id]) { _ in }.documentID
        let version = try #require(try await f.store.documents().first(where: { $0.id == id })).currentVersion.id
        for selection in [KnowledgeQuestionOptions(), .init(selected: [.document(id: id, version: version)])] {
            for name in ["XL", "M"] {
                let question = "Сколько стоит тариф \(name)?"
                await #expect(throws: KnowledgeAnswerError.noContext) {
                    try await f.service.prepare(question: question, projectID: a.id,
                                                retrievalQuery: LocalQuestion(question).lookupText, options: selection)
                }
            }
            for (name, row) in [("Сирень", "Сирень,4275"), ("Сирень Плюс", "Сирень Плюс,9900"), ("S", "S,2500")] {
                let question = "Кратко, сколько стоит тариф \(name)?"
                let request = try await f.service.prepare(question: question, projectID: a.id,
                    retrievalQuery: LocalQuestion(question).lookupText, options: selection)
                #expect(request.excerpts == ["Тариф,Цена\n" + row])
            }
        }
        #expect(f.spy.calls == 0)
    }

    @Test func preciseCSVPreviewMatchesTransportWithoutAdjacentRows() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project()
        let file = f.root.appendingPathComponent("Цены.csv")
        let body = "Тариф,Стоимость,Дата\nСирень,4275 рублей,15 марта\nКлевер,3800 рублей,20 апреля"
        try Data(body.utf8).write(to: file)
        let id = try await f.importer.importFile(id: UUID(), url: file, projectIDs: [a.id], targetID: nil) { _ in }.documentID
        let doc = try #require(try await f.store.documents().first(where: { $0.id == id }))
        let selection = KnowledgeQuestionOptions(selected: [.document(id: id, version: doc.currentVersion.id)])
        for options in [KnowledgeQuestionOptions(), selection] {
            let query = try await f.service.prepare(question: "Сколько стоит Клевер?", projectID: a.id,
                                                    retrievalQuery: "тариф клевер", options: options)
            #expect(query.excerpts == ["Тариф,Стоимость,Дата\nКлевер,3800 рублей,20 апреля"])
            let permit = try await f.service.approve(query)
            let result = try await f.service.answer(query, consent: permit)
            let sent = try #require(f.spy.messages.last?.content)
            #expect(!sent.contains("4275") && !sent.contains("Сирень") && sent.contains("3800"))
            let link = try await f.service.openCitation("S1", in: result)
            #expect(link.hit.chunk.text.contains("4275"), "Navigation must resolve the original, unmodified source")
        }
        for needle in ["сирень", "4275"] {
            var literal = selection
            literal.summarizeSelection = true // caller misclassified the question
            if needle == "сирень" { literal.literal = needle }
            let narrow = try await f.service.prepare(question: "Что в документе Тарифы про \(needle)?",
                                                     projectID: a.id, retrievalQuery: needle, options: literal)
            #expect(narrow.excerpts == ["Тариф,Стоимость,Дата\nСирень,4275 рублей,15 марта"])
        }
        await #expect(throws: KnowledgeAnswerError.noContext) {
            try await f.service.prepare(question: "Тариф Роза", projectID: a.id, retrievalQuery: "тариф роза", options: selection)
        }
        #expect(f.spy.calls == 2)
    }

    @Test func selectedIdentifiersAndQuotedPhrasesRequireExactMatches() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project(), b = try await f.project("Б")
        let id = try await f.document("Сделка 1423. Продукт синий, новый маршрут.", owners: [b.id])
        let doc = try #require(try await f.store.documents().first(where: { $0.id == id }))
        let selected = KnowledgeQuestionOptions(selected: [.document(id: id, version: doc.currentVersion.id)], libraryProjects: [a.id, b.id])
        await #expect(throws: KnowledgeAnswerError.noContext) {
            try await f.service.prepare(question: "Найди 42", projectID: a.id, retrievalQuery: "сделк 42", options: selected)
        }
        var literal = selected
        literal.literal = "синий маршрут"
        do {
            _ = try await f.service.prepare(question: "синий маршрут", projectID: a.id, options: literal)
            Issue.record("A quoted phrase may not be assembled from distant tokens")
        } catch { #expect(error as? KnowledgeAnswerError == .noContext) }
        let hit = try await f.service.prepare(question: "Сделка 1423", projectID: a.id, options: selected)
        #expect(hit.approvalProjectIDs == [a.id, b.id])
        #expect(f.spy.calls == 0)
    }

    @Test func policyDialogNeverSelectsAnotherProjectByDefault() {
        let a = UUID(), b = UUID()
        #expect(ProjectCloudSettings.selection(b, ids: [a,b]) == b)
        #expect(ProjectCloudSettings.selection(b, ids: [a]) == nil)
        #expect(ProjectCloudSettings.selection(nil, ids: [a,b]) == nil)
        #expect(ProjectCloudSettings.selection(nil, ids: [b]) == b)
    }

    @Test func selectedQuestionNeverTransmitsUnmatchedChunks() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project()
        let id = try await f.document("Клевер. " + String(repeating: "Обсуждение. ", count: 200) + "Отдельная строка 900502", owners: [p.id])
        let doc = try #require(try await f.store.documents().first(where: { $0.id == id }))
        let selection = KnowledgeQuestionOptions(selected: [.document(id: id, version: doc.currentVersion.id)])
        let request = try await f.service.prepare(question: "Клевер", projectID: p.id, options: selection)
        #expect(request.hits.count == 1)
        let consent = try await f.service.approve(request)
        _ = try await f.service.answer(request, consent: consent)
        let data = try #require(f.spy.messages.last?.content)
        #expect(data.contains("Клевер") && !data.contains("900502"))
        await #expect(throws: KnowledgeAnswerError.noContext) {
            try await f.service.prepare(question: "Сирень", projectID: p.id, options: selection)
        }
    }

    @Test func libraryScopeExcludesArchivedRowsBeforeRankingAndLimits() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project("Рабочий")
        let other = try await f.project("История", policy: .localOnly)
        let target = try await f.document(String(repeating: "длинная строка ", count: 65) + "Релиз", owners: [p.id])
        for n in 1...32 { _ = try await f.document("Релиз \(n)", owners: [other.id]) }
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id,
                                                   options: .init(libraryProjects: [p.id]))
        #expect(!request.denied)
        #expect(request.hits.map(\.source.key.externalID) == [target.uuidString])
        #expect(!request.searchResponse.limited)
        #expect(request.checkpoint.projects.map(\.id) == [p.id])
    }

    @Test func directQuestionIncludesOnlyUserTextRequiresApprovalAndRemainsSingleUse() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project("Другой проект")
        _ = try await f.document("Контрольная строка 4428", owners: [p.id])
        let options = KnowledgeQuestionOptions(direct: true, brief: true)
        let first = try await f.service.prepare(question: "Предложи название", projectID: p.id, options: options)
        #expect(first.hits.isEmpty)
        #expect(f.spy.calls == 0)
        await #expect(throws: KnowledgeQuestionError.consentRequired) { try await f.service.answer(first) }
        let request = try await f.service.prepare(question: "Предложи название", projectID: p.id, options: options)
        let token = try await f.service.approve(request)
        f.spy.reply = "Лаванда"
        let result = try await f.service.answer(request, consent: token)
        #expect(result.answer.text == "Лаванда")
        #expect(f.spy.messages.last?.content == "Предложи название")
        #expect(!f.spy.messages.contains { $0.content.contains("4428") || $0.content.contains("Другой проект") })
        await #expect(throws: KnowledgeQuestionError.invalidConsent) { try await f.service.answer(request, consent: token) }
        #expect(f.spy.calls == 1)
    }

    @Test func directCannotBypassLocalOnlyOrRevokedPermission() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project("Общий", policy: .localOnly)
        let options = KnowledgeQuestionOptions(direct: true)
        let blocked = try await f.service.prepare(question: "Подготовь письмо", projectID: p.id, options: options)
        #expect(blocked.denied)
        await #expect(throws: KnowledgeAnswerError.cloudNotAllowed) { try await f.service.approve(blocked) }
        try await f.store.setCloudPolicy(.askEveryTime, for: p.id)
        let request = try await f.service.prepare(question: "Подготовь письмо", projectID: p.id, options: options)
        let token = try await f.service.approve(request)
        f.spy.beforeGate = { try await f.store.setCloudPolicy(.localOnly, for: p.id) }
        await #expect(throws: KnowledgeQuestionError.staleContext) { try await f.service.answer(request, consent: token) }
        #expect(f.spy.calls == 0)
    }

    @Test func explicitLibraryScopeExcludesUnassignedAndArchivedAndRequiresEveryOwner() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let a = try await f.project("План"), b = try await f.project("Продажи")
        let archived = try await f.project("Архив", policy: .localOnly)
        _ = try await f.document("Релиз в марте", owners: [a.id])
        _ = try await f.document("Релиз в апреле", owners: [b.id])
        _ = try await f.document("Релиз в сентябре", owners: [archived.id])
        _ = try await f.document("Релиз без проекта", owners: [])
        let options = KnowledgeQuestionOptions(libraryProjects: [a.id, b.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: a.id, options: options)
        #expect(request.hits.count == 2)
        #expect(request.approvalProjectIDs == [a.id, b.id])
        #expect(f.spy.calls == 0)
        await #expect(throws: KnowledgeAnswerError.foreignContext) {
            try await f.store.questionCheckpoint(projectID: a.id, hits: request.hits)
        }
        let token = try await f.service.approve(request)
        _ = try await f.service.answer(request, consent: token)
        let payload = try #require(f.spy.messages.last?.content)
        #expect(payload.contains("апреле") && payload.contains("марте"))
        #expect(!payload.contains("сентябре") && !payload.contains("без проекта"))
        _ = try await f.document("Релиз общий", owners: [b.id, archived.id])
        let denied = try await f.service.prepare(question: "Релиз", projectID: a.id, options: options)
        #expect(denied.denied)
        await #expect(throws: KnowledgeAnswerError.cloudNotAllowed) { try await f.service.approve(denied) }
        #expect(f.spy.calls == 1)
    }

    @Test func selectedDocOnlyAcceptsExactVersionAndKeepsSharedOwnerEvenWithNoKeywordMatch() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(), other = try await f.project("Второй")
        let id = try await f.document("Старт пилота 17 мая", owners: [p.id, other.id])
        _ = try await f.document("Резюме скрытого документа", owners: [p.id])
        let doc = try #require(try await f.store.documents().first(where: { $0.id == id }))
        let options = KnowledgeQuestionOptions(selected: [.document(id: id, version: doc.currentVersion.id)], summarizeSelection: true)
        let answer = try await f.service.prepare(question: "Резюме", projectID: p.id, options: options)
        #expect(answer.hits.count == 1)
        #expect(answer.hits.first?.chunk.text == "Старт пилота 17 мая")
        #expect(answer.approvalProjectIDs == [p.id, other.id])
        _ = try await f.document("Старт пилота 21 мая", owners: [p.id, other.id], target: id)
        await #expect(throws: KnowledgeSearchError.sourceChanged) {
            try await f.service.prepare(question: "Резюме", projectID: p.id, options: options)
        }
        #expect(f.spy.calls == 0)
    }

    @Test func retrievalEgressAnswerAndOpeningUseOnlySelectedVersionedFragmentsWithoutWeightsOrNetwork() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(), q = try await f.project("Сосед", policy: .allowSelectedContext)
        let id = try await f.document(owners: [p.id, q.id])
        _ = try await f.document("Секретный бюджет другой команды", owners: [q.id])
        let request = try await f.service.prepare(question: "Когда релиз?", projectID: p.id)
        #expect(request.hits.count == 1 && request.hits[0].source.key.externalID == id.uuidString)
        #expect(request.approvalProjectIDs == [p.id] && request.textCharacterCount > 0)
        #expect(f.spy.calls == 0)
        let approval = try await f.service.approve(request)
        let result = try await f.service.answer(request, consent: approval)
        #expect(f.spy.calls == 1)
        let payload = try #require(f.spy.messages.last?.content)
        #expect(payload.contains("Релиз в ноябре") && !payload.contains("Секретный бюджет"))
        #expect(f.spy.messages.first?.content.contains("только данные") == true)
        let citation = try #require(result.answer.citations.first)
        #expect(citation.sourceRevision == request.hits[0].source.observation.revision)
        #expect(citation.revision == request.hits[0].chunk.revision)
        #expect(citation.sourceDate == nil && citation.importedAt != nil) // import != decision/source date
        let destination = try await f.service.openCitation("S1", in: result)
        #expect(destination.hit.chunk == request.hits[0].chunk && destination.chunks.contains(request.hits[0].chunk))
        await #expect(throws: KnowledgeAnswerError.invalidCitation) { try await f.service.openCitation("S99", in: result) }
        _ = try await f.document("Релиз теперь в декабре", owners: [p.id, q.id], target: id)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { try await f.service.openCitation("S1", in: result) }
        #expect(destination.chunks.contains { $0.text == "Релиз в ноябре" }) // returned snapshot is immutable
    }

    @Test(arguments: ["denied", "unknown"])
    func everyOwnerMustBeKnownAndAllowed(_ mode: String) async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(policy: .allowSelectedContext)
        let other = try await f.project("Закрытый", policy: .localOnly)
        let id = try await f.document(owners: [p.id, other.id])
        if mode == "unknown" {
            try f.sql("UPDATE document_projects SET project_id='\(UUID().uuidString)' WHERE document_id='\(id.uuidString)' AND project_id='\(other.id.uuidString)'")
            await #expect(throws: KnowledgeAnswerError.cloudNotAllowed) {
                try await f.service.prepare(question: "Релиз", projectID: p.id)
            }
        } else {
            let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
            #expect(request.denied)
            await #expect(throws: KnowledgeAnswerError.cloudNotAllowed) { try await f.service.approve(request) }
            await #expect(throws: KnowledgeAnswerError.cloudNotAllowed) { try await f.service.answer(request) }
        }
        #expect(f.spy.calls == 0)
    }

    @Test(arguments: ["policy", "policyABA", "owners", "ownersABA", "revision", "deleted", "file", "recreate", "model", "modelABA"])
    func finalTransportGateRejectsChangesAfterConsent(_ change: String) async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(), other = try await f.project("Другой")
        let id = try await f.document(owners: [p.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
        let approval = try await f.service.approve(request)
        let hit = try #require(request.hits.first)
        f.spy.beforeGate = {
            switch change {
            case "policy", "policyABA":
                try await f.store.setCloudPolicy(.localOnly, for: p.id)
                if change == "policyABA" { try await f.store.setCloudPolicy(.askEveryTime, for: p.id) }
            case "owners", "ownersABA":
                try f.sql("INSERT INTO document_projects VALUES ('\(id.uuidString)', '\(other.id.uuidString)')")
                if change == "ownersABA" { try f.sql("DELETE FROM document_projects WHERE project_id='\(other.id.uuidString)'") }
            case "revision": _ = try await f.document("Релиз перенесён", owners: [p.id], target: id)
            case "deleted": try await f.store.removeEmbeddingSource(hit.source.key)
            case "file", "recreate":
                let file = try await f.importer.fileURL(for: try #require(hit.source.document))
                let bytes = try Data(contentsOf: file)
                if change == "recreate" { try FileManager.default.removeItem(at: file) }
                try (change == "file" ? Data("Подмена".utf8) : bytes).write(to: file, options: .atomic)
            case "model", "modelABA":
                try await f.store.activateEmbeddingModel(.init(id: "new-model", dimensions: 2))
                if change == "modelABA" { try f.sql("DELETE FROM embedding_active_model") }
            default: Issue.record("Unexpected fixture")
            }
        }
        do { _ = try await f.service.answer(request, consent: approval); Issue.record("Changed context was sent") }
        catch { #expect(error is KnowledgeSearchError || error is KnowledgeQuestionError) }
        #expect(f.spy.calls == 0)
    }

    @Test func consentIsSingleUseAndBoundToExactQuestionProjectAndService() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(), q = try await f.project("Другой")
        _ = try await f.document(owners: [p.id, q.id])
        let a = try await f.service.prepare(question: "Релиз", projectID: p.id)
        let consent = try await f.service.approve(a)
        let b = try await f.service.prepare(question: "Когда релиз?", projectID: q.id)
        await #expect(throws: KnowledgeQuestionError.invalidConsent) { try await f.service.answer(b, consent: consent) }
        #expect(f.spy.calls == 0)
        let c = try await f.service.prepare(question: "Релиз", projectID: p.id)
        let fresh = try await f.service.approve(c)
        _ = try await f.service.answer(c, consent: fresh)
        await #expect(throws: KnowledgeQuestionError.invalidConsent) { try await f.service.answer(c, consent: fresh) }
        #expect(f.spy.calls == 1)
        let d = try await f.service.prepare(question: "Релиз", projectID: p.id)
        await #expect(throws: KnowledgeQuestionError.consentRequired) { try await f.service.answer(d) }
        let alien = KnowledgeQuestionService(store: f.store, search: f.search, meetingsRoot: f.root.appendingPathComponent("meetings"),
            documentsRoot: f.root.appendingPathComponent("copies"), client: f.spy, model: "test")
        await #expect(throws: KnowledgeQuestionError.superseded) { try await alien.answer(c, consent: fresh) }
        #expect(f.spy.calls == 1)
    }

    @Test(arguments: ["cancelBeforeSend", "cancelAfterSend", "switch", "taskCancel", "policyAfterSend"])
    func cancellationAndLateRepliesCannotPublish(_ action: String) async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(policy: .allowSelectedContext), q = try await f.project("Другой", policy: .allowSelectedContext)
        _ = try await f.document(owners: [p.id, q.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
        if action == "cancelBeforeSend" {
            f.spy.beforeGate = { f.service.cancel() }
        } else if action == "switch" {
            f.spy.afterSend = { _ = try? await f.service.prepare(question: "Релиз", projectID: q.id) }
        } else if action == "policyAfterSend" {
            f.spy.afterSend = { try? await f.store.setCloudPolicy(.localOnly, for: p.id) }
        } else if action == "cancelAfterSend" {
            f.spy.afterSend = { f.service.cancel() }
        } else {
            let entered = IndexGate(), release = IndexGate()
            f.spy.afterSend = { await entered.signal(); await release.wait() }
            let task = Task { try await f.service.answer(request) }
            await entered.wait(); task.cancel(); await release.signal()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(f.spy.calls == 1)
            return
        }
        do { _ = try await f.service.answer(request); Issue.record("Late reply escaped session fence") }
        catch { #expect(error is KnowledgeQuestionError) }
        #expect(f.spy.calls == (action == "cancelBeforeSend" ? 0 : 1))
    }

    @Test(arguments: ["invented", "missingInline", "invalid", "empty", "network", "noKey", "insufficient"])
    func answerValidationAndProviderErrorsAreExplicit(_ kind: String) async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(policy: .allowSelectedContext)
        _ = try await f.document(owners: [p.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
        switch kind {
        case "invented": f.spy.reply = #"{"answer":"Факт [S99].","sources":["S99"],"insufficientEvidence":false}"#
        case "missingInline": f.spy.reply = #"{"answer":"Без ссылки.","sources":["S1"],"insufficientEvidence":false}"#
        case "invalid": f.spy.reply = "не JSON"
        case "empty": f.spy.reply = #"{"answer":" ","sources":[],"insufficientEvidence":true}"#
        case "network": f.spy.failure = URLError(.notConnectedToInternet)
        case "noKey": f.spy.failure = LLMError.noAPIKey
        default: f.spy.reply = #"{"answer":"Нет сведений о сроке.","sources":[],"insufficientEvidence":true}"#
        }
        if kind == "insufficient" {
            let result = try await f.service.answer(request)
            #expect(result.answer.insufficientEvidence && result.answer.citations.isEmpty)
        } else {
            do { _ = try await f.service.answer(request); Issue.record("Expected explicit error") }
            catch {
                switch kind {
                case "network": #expect((error as? URLError)?.code == .notConnectedToInternet)
                case "noKey": #expect(error as? LLMError == .noAPIKey)
                case "invented", "missingInline": #expect(error as? KnowledgeAnswerError == .invalidCitation)
                default: #expect(error as? KnowledgeAnswerError == .invalidAnswer)
                }
            }
        }
        #expect(f.spy.calls == 1)
    }

    @Test(arguments: ["policy", "source", "cancel", "switch"])
    func changesDuringAsynchronousRetrievalCannotProduceReusablePreview(_ change: String) async throws {
        let entered = IndexGate(), release = IndexGate()
        let f = try QuestionFixture(query: { _ in
            await entered.signal(); await release.wait()
            throw LocalIndexingError.missingModel
        })
        defer { f.cleanup() }
        let p = try await f.project(), q = try await f.project("Другой")
        let id = try await f.document(owners: [p.id, q.id])
        try await f.store.activateEmbeddingModel(.init(id: "synthetic", dimensions: 2))
        let preparing = Task { try await f.service.prepare(question: "Релиз", projectID: p.id) }
        await entered.wait()
        switch change {
        case "policy": try await f.store.setCloudPolicy(.localOnly, for: p.id)
        case "source": _ = try await f.document("Релиз другая версия", owners: [p.id, q.id], target: id)
        case "cancel": f.service.cancel()
        default:
            // A new invalid query still replaces the UI session immediately.
            _ = try? await f.service.prepare(question: "", projectID: q.id)
        }
        await release.signal()
        do { _ = try await preparing.value; Issue.record("Stale preparation returned") }
        catch { #expect(error is KnowledgeQuestionError || error is KnowledgeSearchError) }
        #expect(f.spy.calls == 0)
    }

    @Test func meetingCitationKeepsExactReplicaAndRejectsTranscriptRecreation() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(policy: .allowSelectedContext)
        let folder = f.root.appendingPathComponent("meetings/synthetic")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("transcript.json")
        let bytes = try JSONSerialization.data(withJSONObject: ["meetingId": "synthetic", "segments": [
            ["start": 42.5, "end": 55, "text": "Релиз в ноябре"]]])
        try bytes.write(to: file)
        _ = try await MeetingEmbeddingSnapshotReader(root: f.root.appendingPathComponent("meetings")).synchronize(meetingID: "synthetic", store: f.store)
        try await f.store.assignMeeting("synthetic", to: [p.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
        let result = try await f.service.answer(request)
        let opened = try await f.service.openCitation("S1", in: result)
        #expect(opened.hit.chunk.location.startSeconds == 42.5 && opened.hit.chunk.location.endSeconds == 55)
        #expect(result.answer.citations.first?.sourceRevision == opened.hit.source.observation.revision)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: file)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { try await f.service.openCitation("S1", in: result) }
        #expect(f.spy.calls == 1)
    }

    @Test func emptyContextAndInvalidQueriesNeverReachTransportAndPreviewIsBounded() async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let p = try await f.project(policy: .allowSelectedContext)
        await #expect(throws: KnowledgeAnswerError.noContext) { try await f.service.prepare(question: "Релиз", projectID: p.id) }
        await #expect(throws: KnowledgeAnswerError.invalidQuestion) { try await f.service.prepare(question: " ", projectID: p.id) }
        await #expect(throws: KnowledgeSearchError.invalidQuery) { try await f.service.prepare(question: String(repeating: "я", count: 257), projectID: p.id) }
        for i in 0..<15 { _ = try await f.document("Релиз номер \(i)", owners: [p.id]) }
        let request = try await f.service.prepare(question: "Релиз", projectID: p.id)
        #expect(request.hits.count == 12 && request.searchResponse.hits.count == 15 && request.textCharacterCount <= 16_000)
        _ = try await f.service.answer(request)
        let json = try JSONSerialization.jsonObject(with: Data(try #require(f.spy.messages.last?.content).utf8)) as? [String: Any]
        #expect((json?["fragments"] as? [[String: Any]])?.count == 12)
    }
}

@MainActor @Suite struct QuestionFixtureLifecycleTests {
    private enum CallbackFailure: Error { case expected }
    private func exerciseCallback(_ mode: String) async throws {
        let f = try QuestionFixture(); defer { f.cleanup() }
        let project = try await f.project(policy: .allowSelectedContext)
        _ = try await f.document(owners: [project.id])
        let request = try await f.service.prepare(question: "Релиз", projectID: project.id)
        if mode == "throw" {
            f.spy.beforeGate = { _ = f.root; throw CallbackFailure.expected }
            _ = try await f.service.answer(request)
        } else {
            let entered = IndexGate(), release = IndexGate()
            // Deliberately capture the fixture and ignore cooperative cancellation.
            f.spy.afterSend = { _ = f.root; await entered.signal(); await release.wait() }
            let pending = Task { try await f.service.answer(request) }
            await entered.wait(); pending.cancel(); await release.signal()
            await #expect(throws: CancellationError.self) { try await pending.value }
        }
    }
    @Test(arguments: ["throw", "cancel"])
    func throwingAndCancelledCallbacksReleaseFixtureBeforeRootRemoval(_ mode: String) async throws {
        let scope = SQLiteFixtureScope(test: "question-callback-\(mode)")
        try await SQLiteFixtureScope.$current.withValue(scope) {
            try await ProjectDatabase.$lifecycleObserver.withValue({ scope.observe($0) }) {
                if mode == "throw" {
                    await #expect(throws: CallbackFailure.expected) { try await exerciseCallback(mode) }
                } else { try await exerciseCallback(mode) }
                try await scope.finish()
            }
        }
        #expect(scope.trace.filter { $0["stage"] == "root-removed" && $0["exists"] == "false" }.count == 1)
        #expect(!scope.trace.contains { $0["stage"] == "sqlite-failure" || $0["stage"] == "teardown-timeout" })
    }
}
