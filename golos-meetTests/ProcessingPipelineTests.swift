import Testing
import Foundation
@testable import golos_meet

@MainActor
@Suite struct ProcessingPipelineTests {
    // MARK: helpers
    private func tempMeeting(duration: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // фейковые дорожки
        try Data([0x52]).write(to: dir.appendingPathComponent("mic.wav"))
        try Data([0x52]).write(to: dir.appendingPathComponent("system.wav"))
        let meta = MeetingMeta(id: dir.lastPathComponent, source: "kontur.talk",
                               startedAt: Date(timeIntervalSince1970: 0),
                               endedAt: Date(timeIntervalSince1970: TimeInterval(duration)),
                               durationSeconds: duration, status: .recording, asrModel: nil)
        try meta.write(to: dir.appendingPathComponent("meta.json"))
        return dir
    }
    private func readMeta(_ dir: URL) throws -> MeetingMeta {
        try MeetingMeta.decoded(Data(contentsOf: dir.appendingPathComponent("meta.json")))
    }

    final class StubASR: ASRClient {
        let perFile: [String: [TimedSegment]]
        let failing: Bool
        init(perFile: [String: [TimedSegment]] = [:], failing: Bool = false) {
            self.perFile = perFile; self.failing = failing
        }
        func transcribe(fileURL: URL) async throws -> [TimedSegment] {
            if failing { throw ASRError.transcribeFailed("boom") }
            return perFile[fileURL.lastPathComponent] ?? []
        }
    }

    @Test func unexpectedDirectoryNamedAfterATrackIsNeverRemoved() async throws {
        let dir = try tempMeeting(duration: 10)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let invalid = dir.appendingPathComponent("system.wav")
        let sentinel = invalid.appendingPathComponent("notes")
        try fm.removeItem(at: invalid)
        try fm.createDirectory(at: invalid, withIntermediateDirectories: false)
        try Data([9, 8]).write(to: sentinel)
        let result = await ProcessingPipeline(asrFactory: { StubASR() }).process(folder: dir)
        #expect(result == .storage)
        #expect((try? Data(contentsOf: sentinel)) == Data([9, 8]))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("mic.wav").path))
        #expect(try readMeta(dir).status != .discarded)
    }

    @Test func linkedTrackCannotBeReadOrSentToASR() async throws {
        let dir = try tempMeeting(duration: 700)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let input = dir.appendingPathComponent("mic.wav")
        let target = dir.appendingPathComponent("other")
        try fm.moveItem(at: input, to: target)
        try fm.createSymbolicLink(at: input, withDestinationURL: target)
        let result = await ProcessingPipeline(asrFactory: {
            Issue.record("Invalid tracks must be rejected before loading ASR")
            return StubASR()
        }).process(folder: dir)
        #expect(result == .storage)
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
    }

    @Test func shortMeetingIsDiscardedAndAudioDeleted() async throws {
        let dir = try tempMeeting(duration: 120)
        let p = ProcessingPipeline(asrFactory: { StubASR() })
        await p.process(folder: dir)
        let meta = try readMeta(dir)
        #expect(meta.status == .discarded)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.wav").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("system.wav").path))
    }

    @Test func longMeetingProducesTranscriptAndReady() async throws {
        let dir = try tempMeeting(duration: 600)
        let stub = StubASR(perFile: [
            "mic.wav": [TimedSegment(start: 4, end: 9, text: "да")],
            "system.wav": [TimedSegment(start: 0, end: 4, text: "привет")],
        ])
        let p = ProcessingPipeline(asrFactory: { stub })
        await p.process(folder: dir)
        let meta = try readMeta(dir)
        #expect(meta.status == .ready)
        #expect(meta.asrModel == "gigaam-v3")   // дефолтный modelId
        let jsonURL = dir.appendingPathComponent("transcript.json")
        #expect(FileManager.default.fileExists(atPath: jsonURL.path))
        let tr = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: jsonURL))
        #expect(tr.segments.map(\.text) == ["привет", "да"])
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.md").path))
    }

    @Test func asrModelIsThreadedIntoMeta() async throws {
        let dir = try tempMeeting(duration: 600)
        let stub = StubASR(perFile: ["mic.wav": [TimedSegment(start: 0, end: 1, text: "x")]])
        let p = ProcessingPipeline(asrFactory: { stub }, modelId: "whisper-large-v3")
        await p.process(folder: dir)
        let meta = try readMeta(dir)
        #expect(meta.status == .ready)
        #expect(meta.asrModel == "whisper-large-v3")
        let tr = try JSONDecoder().decode(
            Transcript.self,
            from: Data(contentsOf: dir.appendingPathComponent("transcript.json")))
        #expect(tr.asrModel == "whisper-large-v3")
    }

    @Test func noModelKeepsAudioPlayableAndRetryCanRestoreReadyState() async throws {
        let folder = try tempMeeting(duration: 610)
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = ProcessingPipeline(asrFactory: { nil })
        await missing.process(folder: folder)
        let retained = try readMeta(folder)
        #expect(retained.status == nil && retained.asrModel == nil)
        let mic = folder.appendingPathComponent("mic.wav")
        #expect(try Data(contentsOf: mic) == Data([0x52]))
        let pipeline = ProcessingPipeline(asrFactory: { StubASR() })
        await pipeline.process(folder: folder)
        let ready = try readMeta(folder)
        #expect(ready.status == .ready)
        let transcript = folder.appendingPathComponent("transcript.json")
        let previous = try Data(contentsOf: transcript)
        await missing.process(folder: folder)
        #expect(try readMeta(folder) == ready)
        #expect(try Data(contentsOf: transcript) == previous)
    }

    @Test func retryCannotDropAPreviouslyHeardSpeaker() async throws {
        for lost in ["mic.wav", "system.wav"] {
            for missing in [true, false] {
                let dir = try tempMeeting(duration: 605)
                defer { try? FileManager.default.removeItem(at: dir) }
                let original: [String: [TimedSegment]] = [
                    "mic.wav": [.init(start: 0, end: 1, text: "Подтвердили?")],
                    "system.wav": [.init(start: 3, end: 5, text: "Только март.")]
                ]
                let firstPass = StubASR(perFile: original)
                let first = await ProcessingPipeline(asrFactory: { firstPass }, modelId: "old").process(folder: dir)
                try #require(first == nil)
                let files = ["transcript.json", "transcript.md"].map { dir.appendingPathComponent($0) }
                let baseline = try files.map { try Data(contentsOf: $0) }
                if missing { try FileManager.default.removeItem(at: dir.appendingPathComponent(lost)) }
                var partial = original
                partial[lost] = [.init(start: 0, end: 1, text: "  ")]
                let secondPass = StubASR(perFile: partial)
                let issue = await ProcessingPipeline(asrFactory: { secondPass }, modelId: "replacement",
                    onTranscriptCommitted: { _ in Issue.record("Published a one-sided conversation") }).process(folder: dir)
                #expect(issue == .missingSpeaker)
                #expect(try readMeta(dir).status == .ready)
                #expect(try readMeta(dir).asrModel == "old")
                #expect(try files.map { try Data(contentsOf: $0) } == baseline)
            }
        }
    }

    @Test func aMissingOrBrokenIndexNeverAllowsLossOfTheOnlyReadableExport() async throws {
        for damaged in [false, true] {
            let dir = try tempMeeting(duration: 600)
            defer { try? FileManager.default.removeItem(at: dir) }
            let mic = TimedSegment(start: 2, end: 3, text: "Согласовали?")
            let original = StubASR(perFile: ["mic.wav": [mic], "system.wav": [.init(start: 4, end: 5, text: "Только первый этап.")]])
            let first = await ProcessingPipeline(asrFactory: { original }, modelId: "first").process(folder: dir)
            try #require(first == nil)
            let json = dir.appendingPathComponent("transcript.json")
            let markdown = dir.appendingPathComponent("transcript.md")
            let previous = try Data(contentsOf: markdown)
            if damaged { try Data("{".utf8).write(to: json) }
            else { try FileManager.default.removeItem(at: json) }
            try FileManager.default.removeItem(at: dir.appendingPathComponent("system.wav"))
            let partial = StubASR(perFile: ["mic.wav": [mic]])
            let issue = await ProcessingPipeline(asrFactory: { partial }, modelId: "second").process(folder: dir)
            #expect(issue == .unmatchedExport)
            #expect(try Data(contentsOf: markdown) == previous)
            #expect(try readMeta(dir).asrModel == "first")
        }
    }

    @Test func aCompleteRepeatCanRepairAMissingIndexWhenTheExportMatches() async throws {
        let dir = try tempMeeting(duration: 602)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stub = StubASR(perFile: ["system.wav": [.init(start: 4, end: 5, text: "Первый этап.")]])
        let pipeline = ProcessingPipeline(asrFactory: { stub }, modelId: "first")
        let first = await pipeline.process(folder: dir)
        try #require(first == nil)
        let json = dir.appendingPathComponent("transcript.json")
        let previous = try Data(contentsOf: json)
        try FileManager.default.removeItem(at: json)
        let second = await pipeline.process(folder: dir)
        #expect(second == nil)
        #expect(try Data(contentsOf: json) == previous)
    }

    @Test func aRealSingleSpeakerRecordingCanStillBeReprocessed() async throws {
        let dir = try tempMeeting(duration: 605)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("system.wav"))
        for model in ["old", "updated"] {
            let stub = StubASR(perFile: ["mic.wav": [.init(start: 1, end: 2, text: "Запись одной дорожки")]])
            let result = await ProcessingPipeline(asrFactory: { stub }, modelId: model).process(folder: dir)
            #expect(result == nil)
        }
        #expect(try readMeta(dir).asrModel == "updated")
    }

    @Test func silentOrFailedRetryPreservesTheLastUsableTranscript() async throws {
        for failing in [false, true] {
            let dir = try tempMeeting(duration: 610)
            defer { try? FileManager.default.removeItem(at: dir) }
            let recorded = StubASR(perFile: ["mic.wav": [TimedSegment(start: 0, end: 1, text: "Согласовали срок")]])
            await ProcessingPipeline(asrFactory: { recorded }, modelId: "original").process(folder: dir)
            let json = dir.appendingPathComponent("transcript.json")
            let markdown = dir.appendingPathComponent("transcript.md")
            let first = try Data(contentsOf: json)
            let firstExport = try Data(contentsOf: markdown)
            let retry = ProcessingPipeline(asrFactory: { StubASR(failing: failing) },
                config: .init(deleteShortAudio: false), modelId: "new",
                onTranscriptCommitted: { _ in Issue.record("An empty retry replaced a saved transcript") })
            let result = await retry.process(folder: dir)
            #expect(result == (failing ? .transcription : .noSpeech))
            #expect(try readMeta(dir).status == .ready)
            #expect(try readMeta(dir).asrModel == "original")
            #expect(try Data(contentsOf: json) == first)
            #expect(try Data(contentsOf: markdown) == firstExport)
        }
    }

    @Test func asrFailureMarksFailedAndKeepsAudio() async throws {
        let dir = try tempMeeting(duration: 600)
        let p = ProcessingPipeline(asrFactory: { StubASR(failing: true) })
        await p.process(folder: dir)
        let meta = try readMeta(dir)
        #expect(meta.status == .failed)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.wav").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("system.wav").path))
    }

    @Test func archivedMeetingWithoutAudioKeepsTranscript() async throws {
        let dir = try tempMeeting(duration: 600)
        let originalTranscript = Data("{\"segments\":[]}".utf8)
        try originalTranscript.write(to: dir.appendingPathComponent("transcript.json"))
        // Дорожки удалены (встреча архивирована, #129).
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic.wav"))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("system.wav"))

        let p = ProcessingPipeline(asrFactory: { StubASR() })
        await p.process(folder: dir)

        // Пустой транскрипт не перезаписал существующий; статус не изменился.
        #expect(try Data(contentsOf: dir.appendingPathComponent("transcript.json")) == originalTranscript)
        #expect(try readMeta(dir).status == .recording)
    }

    @Test func backfillModeKeepsShortAudio() async throws {
        let dir = try tempMeeting(duration: 120)
        let p = ProcessingPipeline(asrFactory: { StubASR() },
                                   config: .init(thresholdSeconds: 300, deleteShortAudio: false))
        await p.process(folder: dir)
        let meta = try readMeta(dir)
        // короткая в backfill: не discarded-с-удалением; аудио на месте; ASR успешен → ready
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.wav").path))
        #expect(meta.status == .ready)
    }

    @Test func persistentProtectionOverridesDefaultShortFilter() async throws {
        let dir = try tempMeeting(duration: 3)
        defer { try? FileManager.default.removeItem(at: dir) }
        var meta = try readMeta(dir)
        meta.preserveAudio = true
        try meta.write(to: dir.appendingPathComponent("meta.json"))
        let original = try Data(contentsOf: dir.appendingPathComponent("mic.wav"))
        let pipeline = ProcessingPipeline(asrFactory: { StubASR() })
        await pipeline.process(folder: dir)
        #expect(try readMeta(dir).status == .ready)
        #expect(try readMeta(dir).preserveAudio == true)
        #expect(try Data(contentsOf: dir.appendingPathComponent("mic.wav")) == original)
    }

    // MARK: — LLM insights tests (Task 8) — see extension below

    @Test func startupRescuesProcessingAndRecording() throws {
        // отдельный temp-root с встречами в разных статусах
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gm-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func make(_ id: String, _ status: MeetingStatus) throws -> URL {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let m = MeetingMeta(id: id, source: "kontur.talk",
                                startedAt: Date(timeIntervalSince1970: 0),
                                endedAt: Date(timeIntervalSince1970: 600),
                                durationSeconds: 600, status: status, asrModel: nil)
            try m.write(to: dir.appendingPathComponent("meta.json"))
            return dir
        }
        let stuckDir = try make("stuck", .processing)
        let crashedDir = try make("crashed", .recording)
        _ = try make("done", .ready)
        _ = try make("dropped", .discarded)

        let rescued = StartupRescue.run(root: root)

        func status(_ id: String) throws -> MeetingStatus? {
            try MeetingMeta.decoded(Data(contentsOf:
                root.appendingPathComponent("\(id)/meta.json"))).status
        }
        #expect(rescued == [crashedDir, stuckDir])  // recording и processing возвращены (sorted by id)
        #expect(try status("stuck") == .processing)    // статус не изменен
        #expect(try status("crashed") == .recording)   // статус не изменен
        #expect(try status("done") == .ready)        // готовый не тронут
        #expect(try status("dropped") == .discarded) // отброшенный не тронут
    }
}

extension ProcessingPipelineTests {
    // Мок-completer прямо отдаёт готовый JSON инсайтов или бросает.
    struct OKCompleter: ChatCompleter {
        nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
            "{\"title\":\"Умный заголовок\",\"summary\":\"Кратко.\",\"actionPoints\":[{\"text\":\"Сделать\",\"owner\":null}]}"
        }
    }
    struct FailCompleter: ChatCompleter {
        nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
            throw LLMError.http(status: 500, body: "boom")
        }
    }

    @Test func generatesInsightsAndTitleAfterTranscript() async throws {
        let dir = try tempMeeting(duration: 600)
        let stub = StubASR(perFile: ["mic.wav": [TimedSegment(start: 0, end: 1, text: "привет")]])
        let gen = InsightsGenerator(client: OKCompleter(), model: "qwen/qwen3.6-flash")
        let p = ProcessingPipeline(asrFactory: { stub }, insightsGenerator: gen)
        await p.process(folder: dir)

        let meta = try readMeta(dir)
        #expect(meta.status == .ready)
        #expect(meta.title == "Умный заголовок")
        let insURL = dir.appendingPathComponent("insights.json")
        #expect(FileManager.default.fileExists(atPath: insURL.path))
        let ins = try MeetingInsights.decoded(Data(contentsOf: insURL))
        #expect(ins.actionPoints.first?.text == "Сделать")
    }

    @Test func llmFailureKeepsMeetingReadyWithoutInsights() async throws {
        let dir = try tempMeeting(duration: 600)
        let stub = StubASR(perFile: ["mic.wav": [TimedSegment(start: 0, end: 1, text: "привет")]])
        let gen = InsightsGenerator(client: FailCompleter(), model: "m")
        let p = ProcessingPipeline(asrFactory: { stub }, insightsGenerator: gen)
        await p.process(folder: dir)

        let meta = try readMeta(dir)
        #expect(meta.status == .ready)   // НЕ failed — транскрипт валиден
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("insights.json").path))
    }

    @Test func startupResetsSummarizingToReady() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gm-root-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("sum", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let m = MeetingMeta(id: "sum", source: "kontur.talk",
            startedAt: Date(timeIntervalSince1970: 0), endedAt: Date(timeIntervalSince1970: 600),
            durationSeconds: 600, status: .summarizing, asrModel: "gigaam-v3")
        try m.write(to: dir.appendingPathComponent("meta.json"))

        let rescued = StartupRescue.run(root: root)

        let status = try MeetingMeta.decoded(Data(contentsOf: dir.appendingPathComponent("meta.json"))).status
        #expect(status == .ready)   // не failed: транскрипт уже есть, недоделан только LLM
        #expect(rescued.isEmpty)    // summarizing не возвращается в очередь
    }
}
