import Foundation
import Testing
import WorkspaceKit
@testable import golos_meet

@MainActor
@Suite struct WorkspaceKnowledgeTests {
    @Test func privateWorkspaceFilesNeverReachEitherTransientExtractor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appending(path: "Golos Workspace/Workspace.json")
        let legacy = root.appending(path: "Golos Meet Focus 07/Workspace.json")
        for file in [active, legacy] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try #"{"private":"История"}"#.write(to: file, atomically: true, encoding: .utf8)
            let link = root.appendingPathComponent(UUID().uuidString + ".txt")
            try FileManager.default.linkItem(at: file, to: link)
            for input in [file, link] {
                await #expect(throws: DocumentImportError.self) {
                    _ = try await WorkspaceKnowledgeAdapter.extract(input, excluding: active)
                }
                await #expect(throws: DocumentImportError.self) {
                    _ = try await WorkspaceKnowledgeAdapter.folderText(input, excluding: active)
                }
            }
        }
        let userFile = root.appending(path: "Workspace.json")
        try #"{"заказ":"Сирень"}"#.write(to: userFile, atomically: true, encoding: .utf8)
        let text = try await WorkspaceKnowledgeAdapter.folderText(userFile, excluding: active)
        #expect(text.contains("Сирень"))
    }

    struct Fixture {
        let root: URL
        let store: ProjectStore
        let worker: DocumentImporter
        let adapter: WorkspaceKnowledgeAdapter
        let a: UUID
        let b: UUID
        let input: URL

        init(root: URL) async throws {
            self.root = root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let documents = root.appendingPathComponent("documents")
            let meetings = root.appendingPathComponent("meetings")
            let store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
            self.store = store
            let search = KnowledgeSearchService(store: store, meetingsRoot: meetings, documentsRoot: documents,
                queryEmbedding: { _ in throw LocalIndexingError.missingModel })
            self.adapter = WorkspaceKnowledgeAdapter(store: store, search: search, meetingsRoot: meetings, documentsRoot: documents)
            self.a = try await store.createProject(name: "План").id
            self.b = try await store.createProject(name: "План").id
            worker = DocumentImporter(store: store, root: documents)
            input = root.appendingPathComponent("выборка.csv")
        }

        func add(_ text: String, owner: UUID, update: UUID? = nil) async throws -> LibraryDocument {
            try Data(text.utf8).write(to: input, options: .atomic)
            let result = try await worker.importFile(id: UUID(), url: input, projectIDs: [owner], targetID: update) { _ in }
            let rows = try await store.documents()
            return try #require(rows.first { $0.id == result.documentID })
        }
    }

    @Test func manualNotePinsTheSelectedVersionAndKeepsOneEntryAfterDuplicateOrRetraction() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let a = try await f.add("Станция,Коробки\nКлевер,32", owner: f.a)
        let b = try await f.add("Станция,Коробки\nКлевер,18", owner: f.b)
        let doc = a.chatDocument
        let part = try #require(try await f.adapter.read(f.a, document: doc).first(where: { $0.text.contains("32") }))
        let other = try #require(try await f.adapter.read(f.b, document: b.chatDocument).first)
        let route = WorkspaceMemory.Source.document(doc, fragment: part.id)
        let adapter = f.adapter
        await #expect(throws: (any Error).self) { try await adapter.prepareNote(f.b, source: route) }
        await #expect(throws: (any Error).self) {
            try await adapter.prepareNote(f.a, source: .document(doc, fragment: other.id))
        }
        let before = try await f.store.memoryPanelStamp()
        let preview = try await adapter.prepareNote(f.a, source: route)
        #expect(try await f.store.memoryPanelStamp() == before)
        #expect(preview.text == part.text)
        await #expect(throws: (any Error).self) { try await preview.commit(.decision, " \n") }
        await #expect(throws: (any Error).self) { try await preview.commit(.deadline, "2027") }
        #expect(try await adapter.overview(f.a).current.isEmpty)
        let fact = "На станцию Клевер отвезём 32 коробки"
        #expect(try await preview.commit(.decision, fact) == .saved)
        #expect(try await preview.commit(.decision, fact) == .alreadyInHistory)
        let notes = try await adapter.overview(f.a)
        #expect(notes.current.count == 1)
        #expect(notes.current.first?.manual == true)
        #expect(notes.current.first?.sources.first?.passage.id == part.id)
        #expect(try await adapter.overview(f.b).current.isEmpty)
        let event = try #require(try await adapter.journal.heads(projectID: f.a).heads.first?.entry.event)
        #expect(event.ownerProjectIDs == [f.a])
        let lease = try await adapter.journal.beginCorrection(eventID: event.id, intentID: UUID())
        let cancel = MemoryDraft(statement: .init(subject: event.statement.subject, kind: .decision,
            conditions: [:], text: "Поменяли план"), evidenceChunkIDs: [part.id],
            links: [.init(targetID: event.id, kind: .retracts)], action: .retraction)
        _ = try await adapter.journal.publish([cancel], lease: lease)
        let again = try await adapter.prepareNote(f.a, source: route)
        #expect(try await again.commit(.decision, fact) == .alreadyInHistory)
        let withdrawn = try await adapter.overview(f.a)
        #expect(withdrawn.current.isEmpty)
        #expect(withdrawn.withdrawn == [.document(id: doc.id, version: doc.version, fragment: part.id)])
        #expect(try await adapter.overview(f.b).withdrawn.isEmpty)
        #expect(try await adapter.journal.history(projectID: f.a).entries.count == 2)
    }

    @Test func noteCommitRefusesDocumentReplacementOrOwnershipChangeEvenWhenReverted() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let doc = try await f.add("План,Сумма\nМарт,76", owner: f.a)
        let part = try #require(try await f.adapter.read(f.a, document: doc.chatDocument).first)
        let route = WorkspaceMemory.Source.document(doc.chatDocument, fragment: part.id)
        let preview = try await f.adapter.prepareNote(f.a, source: route)
        try await f.store.assignDocument(doc, to: [f.b])
        let changed = try #require(try await f.store.documents().first)
        try await f.store.assignDocument(changed, to: [f.a])
        await #expect(throws: (any Error).self) { try await preview.commit(.agreement, "Сумма 76") }
        let current = try await f.adapter.prepareNote(f.a, source: route)
        _ = try await f.add("План,Сумма\nМарт,89", owner: f.a, update: doc.id)
        await #expect(throws: (any Error).self) { try await current.commit(.agreement, "Сумма 76") }
        await #expect(throws: (any Error).self) { try await f.adapter.prepareNote(f.a, source: route) }
        #expect(try await f.adapter.journal.history(projectID: f.a).entries.isEmpty)
    }

    @Test func changingOnlyMeetingTitleCannotRepublishRetractedManualNote() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let url = dir.appendingPathComponent("meetings/port", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let line = "Решили отправить ящик на западный причал."
        let data = try JSONSerialization.data(withJSONObject: ["meetingId":"port", "segments":[
            ["start": 68.0, "end": 74.0, "text": line]
        ]])
        try data.write(to: url.appendingPathComponent("transcript.json"))
        let meta = url.appendingPathComponent("meta.json")
        try JSONSerialization.data(withJSONObject: ["title": "Приёмка"]).write(to: meta)
        try await f.store.assignMeeting("port", to: [f.a])
        let route = WorkspaceMemory.Source.recording(id: "port", start: 68, lineDigest: WorkspaceMemory.lineDigest(line))
        let note = try await f.adapter.prepareNote(f.a, source: route)
        #expect(try await note.commit(.decision, line) == .saved)
        let event = try #require(try await f.adapter.journal.heads(projectID: f.a).heads.first?.entry.event)
        #expect(event.sources.first?.title == "Приёмка")
        let lease = try await f.adapter.journal.beginCorrection(eventID: event.id, intentID: UUID())
        let cancel = MemoryDraft(statement: .init(subject: event.statement.subject, kind: .decision,
            conditions: [:], text: "Выбрали восточный причал"), evidenceChunkIDs: Set(event.evidenceChunkIDs),
            links: [.init(targetID: event.id, kind: .retracts)], action: .retraction)
        _ = try await f.adapter.journal.publish([cancel], lease: lease)
        try JSONSerialization.data(withJSONObject: ["title": "Итоги приёмки"]).write(to: meta, options: .atomic)
        let renamed = try await f.adapter.prepareNote(f.a, source: route)
        #expect(try await renamed.commit(.decision, line) == .alreadyInHistory)
        let result = try await f.adapter.overview(f.a)
        #expect(result.current.isEmpty)
        #expect(result.withdrawn == [.recording(id: "port", start: 68, digest: WorkspaceMemory.lineDigest(line))])
        #expect(try await f.adapter.journal.history(projectID: f.a).entries.count == 2)
    }

    @Test func correctedIndexedChunkCoversItsWholeUtteranceButNotTheAdjacentSpeaker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root: root)
        let folder = root.appendingPathComponent("meetings/port")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sentence = "Решили отправить ящик на западный причал."
        let line = sentence + String(repeating: " Дальше обсуждали график судов.", count: 70)
            + " Для отправки попросили синий контейнер."
        let other = "Второй груз передадим на север."
        let data = try JSONSerialization.data(withJSONObject: ["meetingId": "port", "segments": [
            ["start": 68.0, "end": 174.0, "text": line], ["start": 68.0, "end": 75.0, "text": other]
        ]])
        try data.write(to: folder.appendingPathComponent("transcript.json"))
        try await f.store.assignMeeting("port", to: [f.a])
        let digest = WorkspaceMemory.lineDigest(line)
        let source = WorkspaceMemory.Source.recording(id: "port", start: 68, lineDigest: digest)
        let preview = try await f.adapter.prepareNote(f.a, source: source)
        let chunks = try await f.adapter.transcripts.read(meetingID: "port").chunks
        let first = try #require(chunks.first)
        try #require(preview.fragments.count > 1)
        #expect(preview.fragments == chunks.dropLast().map(\.id))
        #expect(preview.text == first.text && first.text.hasPrefix(sentence) && first.text != line)
        let lastID = try #require(preview.fragments.last)
        let route = WorkspaceMemory.Source.recording(id: "port", start: 68, lineDigest: digest, fragment: lastID)
        let last = try await f.adapter.prepareNote(f.a, source: route)
        #expect(last.text.contains("синий контейнер"))
        let wrong = WorkspaceMemory.Source.recording(id: "port", start: 68, lineDigest: digest, fragment: chunks.last?.id)
        await #expect(throws: (any Error).self) { try await f.adapter.prepareNote(f.a, source: wrong) }
        let catalog = try await f.store.knowledgeSearchCatalog(scope: .project(f.a))
        var entry = try #require(catalog.sources.first { $0.key.externalID == "port" })
        entry.title = await f.adapter.reader.title(entry)
        let hit = KnowledgeSearchHit(source: entry, chunk: first, model: catalog.model, scope: .project(f.a),
                                     matchedWords: true, matchedMeaning: false, fileStamp: try await f.adapter.reader.identity(entry))
        let lease = try await f.adapter.journal.begin(projectID: f.a, producerKey: "long-meeting", hits: [hit])
        let statement = MemoryStatement(subject: "Приёмка", kind: .decision, conditions: [:], text: sentence)
        _ = try await f.adapter.journal.publish([.init(statement: statement, evidenceChunkIDs: [first.id])], lease: lease)
        let event = try #require(try await f.adapter.journal.heads(projectID: f.a).heads.first?.entry.event)
        let correction = try await f.adapter.journal.beginCorrection(eventID: event.id, intentID: UUID())
        let fixed = MemoryDraft(statement: .init(subject: statement.subject, kind: .decision,
            conditions: [:], text: "Выбрали восточный причал"), evidenceChunkIDs: [first.id])
        _ = try await f.adapter.journal.publish([fixed], lease: correction)
        let view = try await f.adapter.overview(f.a)
        #expect(!view.omitted)
        #expect(view.current.first?.text == fixed.statement.text)
        #expect(view.withdrawn == [.recording(id: "port", start: 68, digest: digest)])
        #expect(try await last.commit(.agreement, "Попросили синий контейнер") == .saved)
        #expect(try await f.adapter.journal.heads(projectID: f.a).heads.contains {
            $0.entry.event.evidenceChunkIDs.contains(lastID)
        })
    }

    @Test func noteOnMeetingRequiresMatchingQuoteAndTimeBeforeAndAfterPreview() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let url = dir.appendingPathComponent("meetings/seminar", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let line = "Когда открыть выставку?"
        func write(_ text: String) throws {
            let data = try JSONSerialization.data(withJSONObject: ["meetingId":"seminar", "segments":[
                ["start": 19.5, "end": 24.0, "text": text, "speaker": "Вера"], ["start": 19.5, "end": 23.0, "text": "Другой вопрос", "speaker": "Мария"]
            ]])
            try data.write(to: url.appendingPathComponent("transcript.json"), options: .atomic)
        }
        try write(line)
        try await f.store.assignMeeting("seminar", to: [f.a])
        let route = WorkspaceMemory.Source.recording(id: "seminar", start: 19.5, lineDigest: WorkspaceMemory.lineDigest(line))
        await #expect(throws: (any Error).self) { try await f.adapter.prepareNote(f.b, source: route) }
        let preview = try await f.adapter.prepareNote(f.a, source: route)
        #expect(preview.text == line)
        #expect(try await preview.commit(.openQuestion, line) == .saved)
        #expect(try await f.adapter.overview(f.a).current.first?.kind == .openQuestion)
        let event = try #require(try await f.adapter.journal.heads(projectID: f.a).heads.first?.entry.event)
        let lease = try await f.adapter.journal.beginCorrection(eventID: event.id, intentID: UUID())
        let draft = MemoryDraft(statement: .init(subject: event.statement.subject, kind: .openQuestion,
                                conditions: [:], text: "Когда состоится открытие после ремонта?"),
                                evidenceChunkIDs: Set(event.evidenceChunkIDs))
        _ = try await f.adapter.journal.publish([draft], lease: lease)
        let corrected = try await f.adapter.overview(f.a)
        #expect(corrected.current.first?.text == draft.statement.text)
        let pinned = try #require(corrected.current.first)
        #expect(pinned.participants == ["Вера"])
        #expect(pinned.recordedAt != nil)
        #expect(try #require(pinned.version) > 1)
        #expect(corrected.withdrawn == [.recording(id: "seminar", start: 19.5, digest: WorkspaceMemory.lineDigest(line))])
        let stale = try await f.adapter.prepareNote(f.a, source: route)
        try write("Перенесли открытие")
        await #expect(throws: (any Error).self) { try await stale.commit(.decision, line) }
        await #expect(throws: (any Error).self) { try await f.adapter.prepareNote(f.a, source: route) }
        #expect(try await f.adapter.overview(f.a).current.isEmpty)
        #expect(try await f.adapter.journal.history(projectID: f.a).entries.count == 2)
    }

    @Test func memoryAnswerValidatesCurrentHeadsRevisionsAndOwnershipBeforeReturningEvidence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let doc = try await f.add("Поставка,Участок\nСапфир,семь", owner: f.a)
        let query = try await f.adapter.search.search("Сапфир", scope: .project(f.a))
        let hit = try #require(query.hits.first)
        let history = f.adapter.journal
        let lease = try await history.begin(projectID: f.a, producerKey: "memory-preview", hits: [hit])
        let decision = MemoryStatement(subject: "Поставка", kind: .decision, conditions: ["Режим": "При наличии сертификата"], text: "Поставка Сапфира на участок семь")
        let published = try await history.publish([MemoryDraft(statement: decision, evidenceChunkIDs: [hit.chunk.id])], lease: lease)
        #expect(published.eventIDs.count == 1)
        let current = try await f.adapter.overview(f.a)
        #expect(current.current.count == 1)
        #expect(current.current.first?.qualifications == ["Режим — При наличии сертификата"])
        #expect(current.current.first?.sources.first?.ownerID == f.a)
        #expect(current.current.first?.sources.first?.passage.id == hit.chunk.id)
        #expect(try await f.adapter.overview(f.b).current.isEmpty)
        _ = try await f.add("Поставка,Участок\nСапфир,девять", owner: f.a, update: doc.id)
        let stale = try await f.adapter.overview(f.a)
        #expect(stale.current.isEmpty)
        #expect(stale.omitted)
        #expect(try await history.history(projectID: f.a).entries.count == 1)
    }

    @Test func twoDecisionsNeedBothRevisionsAndADeletedSourceNeverReappears() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let history = f.adapter.journal
        var versions = Set<UUID>()
        var ids = [UUID]()
        for (name, value) in [("Альфа", 12), ("Гамма", 21)] {
            let doc = try await f.add("Источник,Лимит,Риск\n\(name),\(value),Есть риск задержки.", owner: f.a)
            versions.insert(doc.chatDocument.version)
            let search = try await f.adapter.search.search(name, scope: .project(f.a))
            let hit = try #require(search.hits.first)
            let lease = try await history.begin(projectID: f.a, producerKey: name, hits: [hit])
            let s = MemoryStatement(subject: "Лимит заявок", kind: .decision, conditions: [:], text: "Лимит заявок равен \(value).")
            let saved = try await history.publish([.init(statement: s, evidenceChunkIDs: [hit.id])], lease: lease)
            ids += saved.eventIDs
        }
        let current = try await f.adapter.overview(f.a)
        #expect(current.current.isEmpty)
        let conflict = try #require(current.conflicts.first)
        #expect(versions.count == 2)
        let citations = [conflict.first, conflict.second].flatMap(\.sources)
        let cited = citations.compactMap { match -> UUID? in
            if case .document(let doc) = match.source { return doc.version }
            return nil
        }
        #expect(Set(cited) == versions)
        #expect(try await f.adapter.overview(f.b).conflicts.isEmpty)
        let event = try await f.store.memoryEvent(try #require(ids.last))
        let lease = try await history.beginCorrection(eventID: event.id, intentID: UUID())
        let corrected = MemoryStatement(subject: event.statement.subject, kind: .decision,
                                         conditions: [:], text: "Лимит заявок равен 12.")
        _ = try await history.publish([.init(statement: corrected, evidenceChunkIDs: Set(event.evidenceChunkIDs))], lease: lease)
        let result = try await f.adapter.overview(f.a)
        #expect(result.current.map(\.text) == [corrected.text])
        #expect(result.conflicts.isEmpty)
        #expect(try await history.history(projectID: f.a).entries.count == 3)
        let search = try await f.adapter.search.search("Гамма", scope: .project(f.a))
        let hit = try #require(search.hits.first)
        let replay = try await history.begin(projectID: f.a, producerKey: "new-extractor", hits: [hit])
        let duplicate = MemoryStatement(subject: "Новый ключ", kind: .decision, conditions: [:], text: event.statement.text)
        _ = try await history.publish([.init(statement: duplicate, evidenceChunkIDs: [hit.id])], lease: replay)
        #expect(try await history.heads(projectID: f.a).heads.count == 1)
        #expect(try await f.adapter.overview(f.a).current.map(\.text) == [corrected.text])

        // A retired quote must also stay out of the *next* conflict graph.
        let doc = try await f.add("Источник,Лимит\nСигма,12", owner: f.a)
        let found = try await f.adapter.search.search("Сигма", scope: .project(f.a))
        let newer = try #require(found.hits.first)
        let later = try await history.begin(projectID: f.a, producerKey: "next", hits: [newer])
        let independent = MemoryStatement(subject: "Новый ключ", kind: .decision, conditions: [:], text: corrected.text)
        _ = try await history.publish([.init(statement: independent, evidenceChunkIDs: [newer.id])], lease: later)
        let fresh = try await f.adapter.overview(f.a)
        #expect(fresh.conflicts.isEmpty)
        #expect(fresh.current.map(\.text) == [corrected.text, corrected.text])
        #expect(try await history.history(projectID: f.a).entries.count == 5)
        try FileManager.default.removeItem(at: try await f.worker.fileURL(for: doc.currentVersion))
        let deleted = try await f.adapter.overview(f.a)
        #expect(deleted.current.map(\.text) == [corrected.text])
        #expect(deleted.conflicts.isEmpty)
        #expect(deleted.omitted)

        // A separate assertion in the same paragraph remains visible.
        let riskLease = try await history.begin(projectID: f.a, producerKey: "independent-risk", hits: [hit])
        let risk = MemoryStatement(subject: "Доступность", kind: .risk, conditions: [:], text: "Есть риск задержки.")
        _ = try await history.publish([.init(statement: risk, evidenceChunkIDs: [hit.id])], lease: riskLease)
        let updated = try await f.adapter.overview(f.a)
        #expect(updated.current.contains(where: { $0.text == risk.text }))
        #expect(!updated.current.contains(where: { $0.text == duplicate.text }))
    }

    @Test func correctingOneDecisionDoesNotHideAnotherDecisionInTheSamePassage() async throws {
        try await checkCorrection(legacy: false)
    }

    @Test func historicalCorrectionSurvivesReindexWithoutRewritingOldEvents() async throws {
        try await checkCorrection(legacy: true)
    }

    private func checkCorrection(legacy: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let history = f.adapter.journal
        _ = try await f.add("Событие,Решения\nПилот,Бюджет на пилот равен 12. Поставка во вторник.", owner: f.a)
        let matches = try await f.adapter.search.search("Пилот", scope: .project(f.a))
        let hit = try #require(matches.hits.first)
        let budget = MemoryStatement(subject: "Бюджет", kind: .decision, conditions: [:], text: "Бюджет на пилот равен 12.")
        let delivery = MemoryStatement(subject: "Поставка", kind: .decision, conditions: [:], text: "Поставка во вторник.")
        func draft(_ statement: MemoryStatement) -> MemoryDraft {
            MemoryDraft(statement: statement, evidenceChunkIDs: [hit.id])
        }
        let lease = try await history.begin(projectID: f.a, producerKey: "pair", hits: [hit])
        let receipt = try await history.publish([draft(budget),draft(delivery)], lease: lease)
        let id = try #require(receipt.eventIDs.first)
        let edit = try await history.beginCorrection(eventID: id, intentID: UUID())
        let amended = MemoryStatement(subject: budget.subject, kind: .decision, conditions: [:], text: "Бюджет на пилот равен 45.")
        _ = try await history.publish([draft(amended)], lease: edit)
        // Build a frozen 1.1 fixture in this test's private temporary directory.
        // Restore the original immutability trigger before testing any reads.
        let file = dir.appending(path: "knowledge.sqlite")
        var oldBodies = [[String]]()
        if legacy {
            let db = try ProjectDatabase(url: file)
            let trigger = try #require(db.rows("SELECT sql FROM sqlite_master WHERE name='memory_events_no_update'").first?.first)
            try db.transaction {
                try db.execute("DROP TRIGGER memory_events_no_update")
                try db.execute("UPDATE memory_events SET body=json_remove(body, '$.claimKey')")
                try db.execute(trigger)
            }
            oldBodies = try db.rows("SELECT body FROM memory_events ORDER BY sequence")
            #expect(oldBodies.count == 3)
            #expect(oldBodies.allSatisfy { !$0[0].contains("claimKey") })
        }
        let expected = Set([amended.text, delivery.text])
        #expect(Set(try await f.adapter.overview(f.a).current.map(\.text)) == expected)
        // A new producer may choose a different subject and punctuation.
        let again = try await history.begin(projectID: f.a, producerKey: "pair-v2", hits: [hit])
        let resurrected = MemoryStatement(subject: "Размер бюджета", kind: .decision, conditions: [:],
                                          text: "БЮДЖЕТ на пилот равен 12!")
        _ = try await history.publish([draft(resurrected), draft(delivery)], lease: again)
        let refreshed = try await f.adapter.overview(f.a)
        #expect(Set(refreshed.current.map(\.text)) == expected)
        #expect(refreshed.conflicts.isEmpty)
        #expect(try await history.heads(projectID: f.a).heads.count == 2)
        #expect(try await history.history(projectID: f.a).entries.count == 5)
        if legacy {
            let db = try ProjectDatabase(url: file)
            #expect(try db.rows("SELECT body FROM memory_events ORDER BY sequence LIMIT 3") == oldBodies)
            #expect(throws: (any Error).self) { try db.execute("UPDATE memory_events SET body='{}'") }
        }
    }

    @Test func manualRisksAndPromisesRemainScopedAndEditable() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let doc = try await f.add("План,Срок\nСогласую поставку,завтра", owner: f.a)
        let ref = doc.chatDocument
        let chunk = try #require(try await f.adapter.read(f.a, document: ref).first)
        for (kind, text) in [(WorkspaceMemory.Kind.risk, "Возможна задержка"), (.promise, "Согласую поставку")] {
            let note = try await f.adapter.prepareNote(f.a, source: .document(ref, fragment: chunk.id))
            #expect(try await note.commit(kind, text) == .saved)
            #expect(try await note.commit(kind, text) == .alreadyInHistory)
        }
        let snapshot = try await f.adapter.overview(f.a)
        #expect(Set(snapshot.current.map(\.kind)) == [.risk, .promise])
        #expect(snapshot.current.allSatisfy { $0.manual && $0.recordedAt != nil && $0.version != nil })
        #expect(try await f.adapter.overview(f.b).current.isEmpty)
        _ = try await f.add("План,Срок\nРешение,позже", owner: f.a, update: doc.id)
        #expect(try await f.adapter.overview(f.a).current.isEmpty)
    }

    @Test func watchedFileUsesFullLocalTextWithoutChunkOverlap() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let text = String(repeating: "Сирень 3000 ", count: 320) + "Клевер 4200"
        try Data(text.utf8).write(to: f.input)
        let value = try await WorkspaceKnowledgeAdapter.folderText(f.input)
        #expect(value == text)
        #expect(try await f.store.documents().isEmpty)
    }

    @Test func temporaryFileHasNoImplicitProjectImport() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        try Data("Временный отчёт,2055".utf8).write(to: f.input)
        let temporary = try await WorkspaceKnowledgeAdapter.extract(f.input)
        #expect(temporary.first?.text.contains("2055") == true)
        #expect(try await f.store.documents().isEmpty)
        #expect(try await f.adapter.lookup(f.a, query: "2055").entries.isEmpty)
    }

    @Test func readAndSearchRespectExactOwnersVersionsAndBytesEvenWithoutEmbeddingModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let row = try await f.add("Код,Стоимость\nСирень,4275", owner: f.a)
        let ref = row.chatDocument
        let chunks = try await f.adapter.read(f.a, document: ref)
        #expect(chunks.first?.text.contains("4275") == true)
        let match = try await f.adapter.lookup(f.a, query: "Сирень")
        #expect(match.entries.first?.passage.id == chunks.first?.id)
        #expect(match.entries.first?.semantic == false)
        #expect(try await f.adapter.lookup(f.b, query: "Сирень").entries.isEmpty)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { _ = try await f.adapter.read(f.b, document: ref) }
        try await f.store.assignDocument(row, to: [f.b])
        await #expect(throws: KnowledgeSearchError.sourceChanged) { try await f.store.assignDocument(row, to: [f.a, f.b]) }
        #expect(try await f.adapter.lookup(f.a, query: "Сирень").entries.isEmpty)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { _ = try await f.adapter.read(f.a, document: ref) }
        let copy = try await f.worker.fileURL(for: row.currentVersion)
        try Data("Подмена".utf8).write(to: copy, options: .atomic)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { _ = try await f.adapter.read(f.b, document: ref) }
    }

    @Test func newOwnerOfCurrentBytesDoesNotInheritAnEarlierPrivateRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let draft = try await f.add("Личное приложение,98543", owner: f.a)
        let published = try await f.add("Финальный бюджет,75000", owner: f.a, update: draft.id)
        let next = try await f.add("Финальный бюджет,75000", owner: f.b)
        #expect(next.id != published.id)
        #expect(try await f.store.versions(for: next.id).count == 1)
        #expect(try await f.adapter.lookup(f.b, query: "98543").entries.isEmpty)
        let model = ProjectLibrary(store: f.store)
        await model.reload()
        #expect(model.displayName(for: f.a) != model.displayName(for: f.b))
    }

    @Test func importingOldCopyInNewProjectDoesNotExposeSubsequentRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = try await Fixture(root: dir)
        let open = "Смета,75000"
        let one = try await f.add(open, owner: f.a)
        let two = try await f.add("Закрытые дополнения,98543", owner: f.a, update: one.id)
        #expect(one.id == two.id)
        await #expect(throws: KnowledgeSearchError.sourceChanged) { _ = try await f.adapter.read(f.a, document: one.chatDocument) }
        let other = try await f.add(open, owner: f.b)
        #expect(other.id != two.id)
        #expect(other.projectIDs == [f.b])
        #expect(try await f.adapter.read(f.b, document: other.chatDocument).first?.text == open)
        #expect(try await f.adapter.lookup(f.b, query: "98543").entries.isEmpty)
        #expect(try await f.adapter.lookup(f.a, query: "98543").entries.count == 1)
    }
}
