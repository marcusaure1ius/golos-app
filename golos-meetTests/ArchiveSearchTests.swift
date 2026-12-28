import Foundation
import Testing
@testable import WorkspaceKit
@testable import golos_meet

/// Per-turn counts, never inferred from a path, index status or number of
/// hits. A direct read has no scans. A lexical scan has zero comparisons.
actor ChatSearchMeter {
    private var scans = [Int]()

    func record(_ matches: WorkspaceMatches) -> WorkspaceMatches {
        scans.append(matches.comparedWindows)
        return matches
    }

    func take() -> [Int] {
        defer { scans.removeAll() }
        return scans
    }

    nonisolated static func validates(_ scans: [Int], hybrid: Bool) -> Bool {
        guard !scans.isEmpty else { return false }
        return scans.allSatisfy { hybrid ? $0 > 0 : $0 == 0 }
    }
}

/// Reproducible archive size probe. This deliberately tests an older recording,
/// repeated titles, identical phrases in different projects, a transcript
/// disappearing from the index, and replacement at exactly the same timecode.
@MainActor @Suite(.serialized)
struct ArchiveSearchTests {
    private struct Probe: Codable {
        let phrase: String
        let project: Int
        let meeting: Int?
        let amount: Int?
    }

    private struct Measurement: Encodable {
        let question: Probe
        let durationMS: Int
        let answer: String
        let references: [String]
        let correct: Bool
        let comparisons: [Int]
    }

    private struct Report: Encodable {
        let meetings: Int
        let utterances: Int
        let hybrid: Bool
        let indexMS: Int
        let refreshMS: [Int]
        let chats: [Measurement]
    }

    private func milliseconds(_ start: ContinuousClock.Instant) -> Int {
        let delta = start.duration(to: .now).components
        return Int(delta.seconds * 1000 + delta.attoseconds / 1_000_000_000_000_000)
    }

    private func recording(_ n: Int) -> String { String(format: "meeting-%03d", n) }
    private let count = 176
    private let lines = 32
    private let position = 23
    private var expectedTime: Double { Double(position * 21) + 0.5 }
    private let cases = [
        Probe(phrase: "янтарный образец", project: 0, meeting: 0, amount: 872),
        Probe(phrase: "янтарный образец", project: 1, meeting: 1, amount: 436),
        Probe(phrase: "лиловый конверт", project: 0, meeting: 88, amount: 241),
        Probe(phrase: "северная пристань", project: 1, meeting: 175, amount: 623),
        Probe(phrase: "северная пристань", project: 0, meeting: nil, amount: nil),
        Probe(phrase: "лиловый конверт", project: 1, meeting: nil, amount: nil),
        Probe(phrase: "бронзовый образец", project: 0, meeting: nil, amount: nil),
        Probe(phrase: "янтарный образец", project: 0, meeting: 0, amount: 872)
    ]
    private let replacement = Probe(phrase: "розовый контейнер", project: 0, meeting: 0, amount: 942)

    private func write(_ number: Int, root: URL, updated: Bool = false) throws {
        let id = recording(number)
        let directory = root.appendingPathComponent(id)
        let start = Date(timeIntervalSince1970: 1_700_000_000 + Double(number * 86_400))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta = MeetingMeta(id: id, source: "synthetic", startedAt: start, endedAt: start.addingTimeInterval(720),
                               durationSeconds: 720, status: .ready, asrModel: "fixture", title: "Поставка образцов")
        try meta.write(to: directory.appendingPathComponent("meta.json"))
        var segments = [TranscriptSegment]()
        for index in 0..<lines {
            let t = Double(index * 21) + 0.5
            let probe = updated ? replacement : cases.first(where: { $0.meeting == number })
            let sentence: String
            if index == position, let probe, let amount = probe.amount {
                sentence = "Позиция «\(probe.phrase)» весит \(amount) г."
            } else {
                sentence = "По заявке \(number * 100 + index) обсудили доставку на склад и состояние упаковки."
            }
            segments.append(.init(start: t, end: t + 6.5, speaker: index.isMultiple(of: 2) ? .me : .participants,
                                  text: sentence))
        }
        let transcript = Transcript(meetingId: id, asrModel: "fixture", segments: segments)
        try JSONEncoder().encode(transcript).write(to: directory.appendingPathComponent("transcript.json"), options: .atomic)
    }

    @Test
    func unchangedMetadataCannotHideChangesOrRestoreAStaleGeneration() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("archive-refresh-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
        let reader = MeetingEmbeddingSnapshotReader(root: root)
        let id = recording(0)
        let file = root.appendingPathComponent(id).appendingPathComponent("transcript.json")
        let key = EmbeddingSourceKey(kind: .meeting, externalID: id)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        func put(_ bytes: Data) throws {
            try bytes.write(to: file)
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        }
        try write(0, root: root)
        let original = try Data(contentsOf: file)
        let modified = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "872 г.", with: "126 г.").utf8)
        try #require(original.count == modified.count && original != modified)
        try put(original)
        try #require(try await reader.synchronize(meetingID: id, store: store))
        let first = try await store.observeEmbeddingSource(key)
        try #require(first.revision != nil)
        try #require(try await reader.synchronize(meetingID: id, store: store))
        #expect(try await store.observeEmbeddingSource(key) == first)
        try put(modified)
        try #require(try await reader.synchronize(meetingID: id, store: store))
        let second = try await store.observeEmbeddingSource(key)
        #expect(second.revision != first.revision && second.generation != first.generation)
        try put(original)
        try #require(try await reader.synchronize(meetingID: id, store: store))
        let third = try await store.observeEmbeddingSource(key)
        #expect(third.revision == first.revision && third.generation != first.generation)
        #expect(try await store.invalidateMeetingEmbedding(key, replacing: first) == false)
        try await store.removeEmbeddingSource(key)
        try #require(try await reader.synchronize(meetingID: id, store: store))
        let recreated = try await store.observeEmbeddingSource(key)
        #expect(recreated.revision == third.revision && recreated.generation != third.generation)

        for damage in [true, false] {
            if damage { try put(Data(repeating: 0, count: original.count)) }
            else { try fm.removeItem(at: file) }
            await #expect(throws: (any Error).self) {
                try await reader.synchronize(meetingID: id, store: store)
            }
            #expect(try await store.observeEmbeddingSource(key).revision == nil)
            try put(original)
            try #require(try await reader.synchronize(meetingID: id, store: store))
            #expect(try await store.observeEmbeddingSource(key).revision == first.revision)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_ARCHIVE_REPORT"] != nil))
    func archiveWithDuplicateTitlesAndAChangedSource() async throws {
        let environment = ProcessInfo.processInfo.environment
        let destination = URL(fileURLWithPath: try #require(environment["GOLOS_ARCHIVE_REPORT"]))
        let weights = environment["GOLOS_MEET_E5_FOLDER"].map { URL(fileURLWithPath: $0) }
        if let weights { try await EmbeddingModelInstaller(root: weights).verifyFolder(weights) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("archive-test-\(UUID())")
        let folder = root.appendingPathComponent("meetings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
        let a = try await store.createProject(name: "Север").id
        let b = try await store.createProject(name: "Юг").id
        for number in 0..<count {
            try write(number, root: folder)
            try await store.assignMeeting(recording(number), to: [number.isMultiple(of: 2) ? a : b])
        }
        let snapshot = try await store.snapshot()
        let library = MeetingLibrary(root: folder)
        library.reload()
        try #require(library.summaries.count == count)
        let runtime = LocalIndexingService(store: store, meetingsRoot: folder, inspect: {
            guard let weights else { return nil }
            return .init(model: .e5Small, folder: weights, load: { try await E5TextEmbedding(folder: weights) })
        })
        do {
            let start = ContinuousClock.now
            await runtime.start()
            await runtime.waitUntilIdle()
            let indexMS = milliseconds(start)
            let jobs = try await store.embeddingJobs()
            try #require(jobs.count == count)
            try #require(jobs.allSatisfy { $0.state == (weights == nil ? .waitingForModel : .ready) })
            var refreshMS = [Int]()
            for _ in 0..<3 {
                let before = ContinuousClock.now
                let invalid = try await runtime.synchronizeForSearch()
                refreshMS.append(milliseconds(before))
                #expect(invalid.isEmpty)
                await runtime.waitUntilIdle()
            }
            let documents = root.appendingPathComponent("documents")
            let search = KnowledgeSearchService(store: store, meetingsRoot: folder, documentsRoot: documents,
                prepare: { try await runtime.synchronizeForSearch() }, queryEmbedding: { try await runtime.embedQuery($0) },
                sourceChanged: { await runtime.changed(source: $0) })
            let adapter = WorkspaceKnowledgeAdapter(store: store, search: search, meetingsRoot: folder, documentsRoot: documents)
            let meter = ChatSearchMeter()
            let knowledge = WorkspaceKnowledge(
                read: { try await adapter.read($0, document: $1) },
                lookup: { try await meter.record(adapter.lookup($0, query: $1.words, question: $1.question, kind: $1.material?.sourceKind)) },
                extract: { try await WorkspaceKnowledgeAdapter.extract($0) }, enqueue: { _, _ in })
            let workspace = WorkspaceKit.Library(location: root.appendingPathComponent("workspace.json"), knowledge: knowledge)
            workspace.url = nil
            workspace.projects = [.empty(name: "Север", id: a), .empty(name: "Юг", id: b)]
            for model in workspace.projects {
                model.linked = true
                workspace.wire(model)
                model.recordingSource = .init(list: { library.chatRecordings(for: $0, snapshot: snapshot) },
                    transcript: { library.chatTranscript(for: $0, key: $1, snapshot: snapshot) },
                    loadTranscript: { try await library.loadChatTranscript(for: $0, key: $1, snapshot: snapshot) },
                    revision: { project, id in
                        guard snapshot.meetingProjects[id]?.contains(project) == true else { return nil }
                        return library.transcriptIdentity(for: id).map(WorkspaceMemory.lineDigest)
                    })
                try #require(model.recordings.count == count / 2)
            }
            var rows = [Measurement]()
            let removed = Probe(phrase: cases[0].phrase, project: 0, meeting: nil, amount: nil)
            for (iteration, probe) in (cases + [removed, replacement, cases[1]]).enumerated() {
                if iteration == cases.count { try write(0, root: folder, updated: true) }
                let model = workspace.projects[probe.project]
                model.threads[0].messages = []
                model.threads[0].draft = "Найди «\(probe.phrase)»"
                let before = ContinuousClock.now
                model.send(using: .local)
                if let request = model.responding { await model.answerTasks[request]?.value }
                let elapsed = milliseconds(before)
                let answer = try #require(model.threads[0].messages.last)
                let refs = answer.citations.map { ($0.recordingID ?? "?") + "/" + ($0.segmentKey ?? "?") }
                let correct: Bool
                if let id = probe.meeting, let amount = probe.amount {
                    let key = "\(recording(id))/\(expectedTime)#\(position)"
                    let expected = "> Позиция «\(probe.phrase)» весит \(amount) г."
                    correct = refs == [key] && answer.answer == expected
                        && answer.citations.first?.recordingDigest != nil
                } else {
                    correct = refs.isEmpty && answer.answer.localizedCaseInsensitiveContains("не наш")
                }
                let scans = await meter.take()
                let measured = ChatSearchMeter.validates(scans, hybrid: weights != nil)
                rows.append(.init(question: probe, durationMS: elapsed, answer: answer.answer, references: refs,
                                  correct: correct && answer.status == nil && measured, comparisons: scans))
            }
            let hybrid = rows.allSatisfy { ChatSearchMeter.validates($0.comparisons, hybrid: true) }
            let report = Report(meetings: count, utterances: count * lines, hybrid: hybrid,
                                indexMS: indexMS, refreshMS: refreshMS, chats: rows)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(report).write(to: destination, options: .atomic)
            for row in rows where !row.correct {
                Issue.record("Проект \(row.question.project), \(row.question.phrase) — \(row.answer) / \(row.references) / \(row.comparisons)")
            }
            await runtime.stop()
        } catch {
            await runtime.stop()
            throw error
        }
    }
}
