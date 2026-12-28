import Foundation
import Testing
@testable import golos_meet

@MainActor @Suite(SQLiteFixtureTrait()) struct MeetingSummaryConsentTests {
    @MainActor final class Client: ChatCompleter {
        var sent = 0
        var requestText = ""
        var before: (() async throws -> Void)?
        var after: (() async throws -> Void)?

        nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
            throw MeetingSummaryIssue.blocked
        }

        nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?,
                                  beforeSending: @escaping @Sendable () async throws -> Void) async throws -> String {
            try await self.check(beforeSending, messages: messages)
        }

        func check(_ gate: @Sendable () async throws -> Void, messages: [ChatMessage]) async throws -> String {
            try await before?()
            try await gate()
            sent += 1
            requestText = messages.last?.content ?? ""
            try await after?()
            return #"{"title":"Смета","summary":"Решение принято.","actionPoints":[]}"#
        }
    }

    @MainActor private final class Fixture {
        let id = "synthetic"
        let folder: URL
        let store: ProjectStore
        let client = Client()
        let transcript: Transcript
        var choice = "test"
        var enabled = true

        init() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("summary-\(UUID())")
            folder = root.appendingPathComponent(id, isDirectory: true)
            let scope = try #require(SQLiteFixtureScope.current)
            scope.register(root: root)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
            scope.register(store: store)
            let meta = MeetingMeta(id: id, source: "mock", startedAt: .now, endedAt: .now, durationSeconds: 7,
                                   status: .ready, asrModel: "local")
            try meta.write(to: folder.appendingPathComponent("meta.json"))
            transcript = Transcript(meetingId: id, asrModel: "local", segments: [
                .init(start: 1, end: 5, speaker: .me, text: "Утвердили смету на май.")
            ])
            try TranscriptMerger.renderJSON(transcript).write(to: folder.appendingPathComponent("transcript.json"))
        }

        func assign(_ policies: [ProjectCloudPolicy]) async throws -> [UUID] {
            var ids = [UUID]()
            for (index, policy) in policies.enumerated() {
                let project = try await store.createProject(name: "Синтетика \(index)")
                try await store.setCloudPolicy(policy, for: project.id)
                ids.append(project.id)
            }
            try await store.assignMeeting(id, to: Set(ids))
            return ids
        }

        func prepare() async throws -> MeetingSummaryConsent {
            try await .prepare(id: id, folder: folder, store: store, configured: { [unowned self] in choice })
        }

        func automatic() -> InsightsGenerator? {
            MeetingSummaryConsent.automatic(folder: folder, store: store, client: client,
                enabled: { [unowned self] in enabled }, configured: { [unowned self] in choice })
        }
    }

    @Test func unassignedOrForbiddenNeverReachesTheTransport() async throws {
        let f = try Fixture()
        let empty = try await f.prepare()
        #expect(empty.blocked && empty.owners.isEmpty)
        #expect(throws: MeetingSummaryIssue.unassigned) { try empty.issue(approvals: [], client: f.client) }
        let owners = try await f.assign([.allowSelectedContext, .localOnly])
        let blocked = try await f.prepare()
        #expect(blocked.owners.count == 2)
        #expect(throws: MeetingSummaryIssue.blocked) { try blocked.issue(approvals: Set(owners), client: f.client) }
        let gen = try #require(f.automatic())
        await #expect(throws: MeetingSummaryIssue.blocked) {
            try await gen.generate(from: f.transcript, meetingId: f.id)
        }
        #expect(f.client.sent == 0)
    }

    @Test func manualContextRequiresAllApprovalsAndCanBeUsedOnlyOnce() async throws {
        let f = try Fixture()
        let owners = try await f.assign([.askEveryTime, .askEveryTime, .allowSelectedContext])
        let permit = try await f.prepare()
        #expect(permit.required == Set(owners.prefix(2)))
        #expect(throws: MeetingSummaryIssue.invalidApproval) {
            try permit.issue(approvals: [owners[0]], client: f.client)
        }
        let gen = try permit.issue(approvals: Set(owners.prefix(2)), client: f.client)
        #expect(throws: MeetingSummaryIssue.invalidApproval) { try permit.issue(approvals: permit.required, client: f.client) }
        let result = try await gen.generate(from: f.transcript, meetingId: f.id)
        #expect(result.title == "Смета")
        #expect(f.client.requestText == InsightsPrompt.dialog(from: permit.transcript))
        await #expect(throws: MeetingSummaryIssue.invalidApproval) {
            try await gen.generate(from: f.transcript, meetingId: f.id)
        }
        #expect(f.client.sent == 1)
    }

    @Test(arguments: ["permission", "model", "file", "owners", "returned"])
    func revokedDuringPreparationOrTransportCannotReplaceAnEarlierSummary(kind: String) async throws {
        let f = try Fixture()
        let owners = try await f.assign([.allowSelectedContext, .askEveryTime])
        let request = try await f.prepare()
        let old = f.folder.appendingPathComponent("insights.json")
        let marker = Data(#"{"summary":"не заменять"}"#.utf8)
        try marker.write(to: old)
        let action: () async throws -> Void = { [unowned f] in
            switch kind {
            case "model": f.choice = "changed"
            case "file":
                let changed = Transcript(meetingId: f.id, asrModel: "local", segments: [
                    .init(start: 1, end: 5, speaker: .participants, text: "Другой текст.")
                ])
                try TranscriptMerger.renderJSON(changed).write(to: f.folder.appendingPathComponent("transcript.json"))
            case "owners": try await f.store.assignMeeting(f.id, to: Set([owners[0]]))
            default: try await f.store.setCloudPolicy(.localOnly, for: owners[0])
            }
        }
        if kind == "returned" { f.client.after = action } else { f.client.before = action }
        let processor = MeetingProcessor()
        await #expect(throws: MeetingSummaryIssue.stale) {
            try await processor.submitSummary(request, approvals: request.required, client: f.client)
        }
        #expect(f.client.sent == (kind == "returned" ? 1 : 0))
        #expect(try Data(contentsOf: old) == marker)
        #expect(try MeetingMeta.decoded(Data(contentsOf: f.folder.appendingPathComponent("meta.json"))).status == .ready)
        #expect(processor.busyMeetingsCount == 0)
    }

    @Test func automaticSummaryRequiresItsOwnSwitchAndPersistentPermissionFromEveryOwner() async throws {
        let f = try Fixture()
        let owners = try await f.assign([.allowSelectedContext, .askEveryTime])
        f.enabled = false
        #expect(f.automatic() == nil)
        f.enabled = true
        let gen = try #require(f.automatic())
        await #expect(throws: MeetingSummaryIssue.blocked) {
            try await gen.generate(from: f.transcript, meetingId: f.id)
        }
        try await f.store.setCloudPolicy(.allowSelectedContext, for: owners[1])
        f.client.before = { [unowned f] in f.enabled = false }
        await #expect(throws: MeetingSummaryIssue.stale) {
            try await gen.generate(from: f.transcript, meetingId: f.id)
        }
        #expect(f.client.sent == 0)
        f.enabled = true; f.client.before = nil
        let result = try await gen.generate(from: f.transcript, meetingId: f.id)
        #expect(result.summary == "Решение принято." && f.client.sent == 1)
    }
}
