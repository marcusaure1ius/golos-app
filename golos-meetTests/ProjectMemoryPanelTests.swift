import Foundation
import SwiftUI
import AppKit
import CryptoKit
import Combine
import Testing
@testable import golos_meet

@MainActor private final class MemoryPanelFixture {
    let base: UpdateFixture
    let worker: ProjectMemoryQueueWorker
    let model: ProjectMemoryPanelModel
    init() throws {
        base = try UpdateFixture()
        worker = .init(store:base.store,meetingsRoot:base.root.appendingPathComponent("meetings"),documentsRoot:base.root.appendingPathComponent("copies"),client:base.spy,model:"fake-only")
        model = .init(store:base.store,worker:worker,meetingsRoot:base.root.appendingPathComponent("meetings"),documentsRoot:base.root.appendingPathComponent("copies"))
        let base = base
        base.spy.afterAttempt = { [weak base] _ in
            guard let base else { return }
            let json = try #require(try JSONSerialization.jsonObject(with:Data(base.spy.payload.utf8)) as? [String:Any])
            let fragments = try #require(json["fragments"] as? [[String:Any]])
            let text = try #require(fragments.first?["text"] as? String)
            var facts: [[String:Any]]
            if text.contains("2026-11-26") || text.contains("2026-12-05") {
                facts = [base.fact(text.contains("2026-12-05") ? "2026-12-05" : "2026-11-26")]
                if text.contains("сделал проверку") { var done = base.fact("сделал проверку",kind:"completionClaim"); done["subject"] = "check:load"; facts.append(done) }
            } else {
                facts = [["subject":"fact:" + MemoryEncoding.hash(text),"kind":"agreement","conditions":[:],"text":text,"action":"assertion","deadline":NSNull(),"decisionDate":NSNull(),"evidence":[["source":"S1","quote":text]],"links":[]]]
            }
            base.spy.reply = try base.response(facts)
        }
        let worker = worker, model = model
        SQLiteFixtureScope.current?.onFinish { @MainActor [weak base, weak worker, weak model] in
            model?.close(); base?.cleanup()
            await worker?.stop()
            SQLiteFixtureScope.current?.note("panel-scope-stop-requested")
        }
    }
    func releaseOnFinish(_ gate: IndexGate) {
        SQLiteFixtureScope.current?.onFinish { await gate.signal() }
    }
    func track(_ panel: ProjectMemoryPanelModel) {
        SQLiteFixtureScope.current?.onFinish { @MainActor [weak panel] in panel?.close() }
    }
    func open(_ project: UUID) async throws { model.projectID = project; try await settle() }
    func settle(_ selected:ProjectMemoryPanelModel? = nil) async throws {
        let target = selected ?? model
        let limit = ContinuousClock.now + .seconds(8)
        while target.busy || target.loading {
            guard ContinuousClock.now < limit else { throw MemoryQueueError.busy }
            try await Task.sleep(for:.milliseconds(5))
        }
        if target.request != nil { await worker.waitUntilIdle() }
    }
    func job(_ source: String) async throws -> MemoryQueueJob { try #require(try await base.store.memoryQueueSnapshot().jobs.first { $0.source.externalID == source && (model.projectID == nil || $0.projectID == model.projectID) }) }
    func cleanup() async { model.close(); await worker.stop(); await worker.waitUntilIdle(); base.cleanup() }
}

@MainActor @Suite(SQLiteFixtureTrait()) struct ProjectMemoryPanelTests {
    @Test func queueReturningAfterSwitchCannotPublishThePreviousProjectsTitles() async throws {
        let f = try MemoryPanelFixture(), a = try await f.base.project(), b = try await f.base.project("Второй")
        f.model.start()
        try await f.open(a)
        let entered = IndexGate(), release = IndexGate()
        f.releaseOnFinish(release)
        let stale = Task { @MainActor in
            await f.model.refreshQueue { id in
                #expect(id == a)
                await entered.signal()
                await release.wait()
                return .init(message: "Название из предыдущего проекта")
            }
        }
        await entered.wait()
        try await f.open(b)
        await release.signal()
        await stale.value
        #expect(f.model.projectID == b)
        #expect(f.model.queue.message != "Название из предыдущего проекта")
        await f.cleanup()
    }

    @Test func narrowWindowsNeverSqueezeMeetingControlsUnderMemory() {
        for width in stride(from: CGFloat(410), through: 1780, by: 4) {
            let side = ProjectMemoryLayout.panelWidth(in: width)
            #expect(side == width || ((380...460).contains(side) && width - side - 1 >= 554))
            if width < 930 { #expect(side == width) }
            if width >= 1050 { #expect(side < width) }
        }
    }

    @Test func projectMenuKeepsTheCurrentProjectEvenIfSelectionChangesDuringAReload() async throws {
        let f = try MemoryPanelFixture(), a = try await f.base.project(), b = try await f.base.project("Второй")
        let panel = ProjectMemoryPanelModel(store: f.base.store, worker: f.worker,
            meetingsRoot: f.base.root.appendingPathComponent("meetings"),
            documentsRoot: f.base.root.appendingPathComponent("copies"), projectID: a, enabled: false)
        f.track(panel)
        panel.start()
        try await f.settle(panel)
        #expect(panel.allowedProjects == [a])
        panel.projectID = b
        try await f.settle(panel)
        #expect(panel.projectID == a)
        #expect(panel.queue.jobs.allSatisfy { $0.projectID == a })
        #expect(f.base.spy.calls == 0)
        panel.close()
        await f.cleanup()
    }

    @Test func readOnlyOverviewShowsConflictsClaimsAndUnknownDatesWithoutChangingGeneration() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        try await f.base.meeting("one",text:"Релиз 2026-11-26",owners:[p])
        await f.worker.start(); await f.worker.waitUntilIdle()
        try await f.base.meeting("two",text:"Релиз 2026-12-05. Я сделал проверку.",owners:[p])
        await f.worker.changed(); await f.worker.waitUntilIdle(); await f.worker.stop()
        let db = try ProjectDatabase(url:f.base.root.appendingPathComponent("knowledge.sqlite"))
        let versions = try db.rows("SELECT * FROM memory_state ORDER BY project_id")
        try await f.open(p)
        #expect(f.model.heads.count == 2 && f.model.history.count == 3 && f.model.queue.jobs.allSatisfy(\.completeCoverage))
        #expect(f.model.heads.contains { $0.head?.conflictingEventIDs.isEmpty == false && !$0.usable })
        #expect(f.model.heads.contains { $0.entry.event.statement.kind == .completionClaim })
        #expect(f.model.history.allSatisfy { $0.entry.event.decisionDate == nil && $0.entry.event.sources.allSatisfy { $0.sourceDate == nil } })
        f.model.filter = "  PRODUCTION  "
        #expect(f.model.visibleHistory.count == 3)
        f.model.filter = "staging"
        #expect(f.model.visibleHistory.isEmpty)
        f.model.filter = ""
        #expect(try db.rows("SELECT * FROM memory_state ORDER BY project_id") == versions)
        #expect(f.base.spy.calls == 2)
        await f.cleanup()
    }

    @Test func verifiedMeetingStartIsDisplayOnlyAndNotADecisionDate() async throws {
        let f = try MemoryPanelFixture(), project = try await f.base.project()
        try await f.base.meeting("known", text: "Релиз 2026-11-26", owners: [project])
        let file = f.base.root.appendingPathComponent("meetings/known/meta.json")
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let meta = MeetingMeta(id: "known", source: "test", startedAt: start, endedAt: start.addingTimeInterval(60),
                               durationSeconds: 60, status: .ready, title: "Встреча")
        try meta.write(to: file)
        await f.worker.start(); await f.worker.waitUntilIdle(); await f.worker.stop()
        try await f.open(project)
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.inspect(event)
        try await f.settle()
        let ref = try #require(f.model.inspected?.sources.first)
        #expect(f.model.meetingStarts[ref.identity] == start)
        #expect(event.decisionDate == nil && ref.sourceDate == nil)
        f.model.dismissDetails()
        #expect(f.model.meetingStarts.isEmpty)
        try Data("{}".utf8).write(to: file)
        f.model.inspect(event)
        try await f.settle()
        #expect(f.model.inspected != nil && f.model.meetingStarts.isEmpty)
        await f.cleanup()
    }

    @Test func oldVersionSourceCannotReopenAsCurrentAndProjectChangeDropsOldInspection() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), q = try await f.base.project("Пустой")
        let doc = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); await f.worker.stop(); try await f.open(p)
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.inspect(event); try await f.settle(); let source = try #require(f.model.inspected?.sources.first)
        _ = try await f.base.document("Релиз 2026-12-05",owners:[p],target:doc)
        f.model.open(source); try await f.settle()
        #expect(f.model.destination == nil && f.model.stale)
        try await f.open(q); f.model.open(source); f.model.inspect(event)
        #expect(f.model.destination == nil && f.model.inspected == nil)
        await f.cleanup()
    }

    @Test func scopedSnapshotAndPagedHistoryDoNotClaimWholeArchiveCoverage() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), q = try await f.base.project("Другой")
        let doc = try await f.base.document(owners:[p]), other = try await f.base.document("Релиз OTHER",owners:[q])
        let h = try await f.base.hit(doc.uuidString,project:p)
        for batch in 0..<2 {
            let lease = try await f.base.history.begin(projectID:p,producerKey:"page-\(batch)",hits:[h])
            _ = try await f.base.history.publish((0..<30).map { .init(statement:.init(subject:"s-\(batch)-\($0)",kind:.agreement,conditions:[:],text:"Факт \(batch)-\($0)"),evidenceChunkIDs:[h.id]) },lease:lease)
        }
        await f.worker.changed(); try await f.open(p)
        #expect(f.model.history.count == 50 && f.model.older != nil && f.model.headsLimited)
        f.model.reload(before:f.model.older); try await f.settle(); #expect(f.model.history.count == 10 && f.model.older == nil && f.model.page != nil)
        try await f.open(q)
        #expect(f.model.queue.jobs.count == 1 && f.model.queue.jobs.first?.source.externalID == other.uuidString)
        #expect(f.base.spy.calls == 0)
        await f.cleanup()
    }

    @Test func inspectionClosesOnFilterOrProjectChangeAndFileChangeMarksSourcesUnconfirmed() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), q = try await f.base.project("Пустой")
        let doc = try await f.base.document(owners:[p])
        await f.worker.start(); await f.worker.waitUntilIdle(); await f.worker.stop()
        let baseline = f.base.spy.calls
        try await f.open(p)
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.inspect(event); try await f.settle()
        #expect(f.model.inspected?.rootEventID == event.id)
        f.model.filter = "новый фильтр"; try await f.settle()
        #expect(f.model.inspected == nil && f.base.spy.calls == baseline)
        f.model.filter = ""; try await f.settle()
        f.model.inspect(event); try await f.settle()
        try await f.open(q)
        #expect(f.model.heads.isEmpty && f.model.inspected == nil && f.model.destination == nil)
        try await f.open(p)
        #expect(f.model.heads.first?.usable == true)
        let version = try #require(try await f.base.store.versions(for:doc).first), file = try await f.base.importer.fileURL(for:version)
        try Data("Синтетический источник изменён извне".utf8).write(to:file,options:.atomic)
        f.model.reload(); try await f.settle()
        #expect(f.model.heads.first?.ancestry == .unconfirmed && f.base.spy.calls == baseline)
        await f.cleanup()
    }

    @Test func meetingScopeAutoSelectsProjectAndFollowsAssignmentChange() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), q = try await f.base.project("Другой")
        try await f.base.meeting("current",text:"Релиз 2026-11-26",owners:[p])
        let center = NotificationCenter(), configuration = PassthroughSubject<(Bool,String),Never>()
        let panel = ProjectMemoryPanelModel(store:f.base.store,worker:f.worker,meetingsRoot:f.base.root.appendingPathComponent("meetings"),documentsRoot:f.base.root.appendingPathComponent("copies"),meetingID:"current",center:center,configuration:configuration.eraseToAnyPublisher())
        f.track(panel)
        await f.worker.start(); await f.worker.waitUntilIdle(); panel.start(); try await f.settle(panel)
        #expect(panel.projectID == p && panel.allowedProjects == [p])
        try await f.base.store.assignMeeting("current",to:[q]); await f.worker.changed(); await f.worker.waitUntilIdle()
        KnowledgeIndexEvents.post(.projects,center:center)
        let deadline = ContinuousClock.now + .seconds(8)
        while panel.projectID != q || panel.loading {
            guard ContinuousClock.now < deadline else { throw MemoryQueueError.busy }; try await Task.sleep(for:.milliseconds(5))
        }
        #expect(panel.allowedProjects == [q] && panel.queue.jobs.allSatisfy { $0.projectID == q })
        configuration.send((false,"Новая модель")); try await f.settle(panel)
        #expect(!panel.enabled && panel.provider == "Новая модель")
        panel.close(); await f.cleanup()
    }

    @Test func renderActualNativePanelStatesWhenExplicitlyRequested() async throws {
        guard let output = ProcessInfo.processInfo.environment["GOLOS_MEET_RENDER_MEMORY_PANEL"], !output.isEmpty else { return }
        let root = URL(fileURLWithPath:output); try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let f = try MemoryPanelFixture(), p = try await f.base.project(), empty = try await f.base.project("Пустой")
        let library = ProjectLibrary(store:f.base.store); await library.reload()
        _ = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        var manifest:[[String:Any]] = []
        func capture(_ name:String, tab:String = "Обзор", height:Int = 1200) throws {
            for dark in [false,true] {
                let palette = dark ? Palette.dark : Palette.light
                let content = ProjectMemoryPanel(model:f.model,initialTab:tab).environmentObject(library)
                    .frame(width:540,height:CGFloat(height)).environment(\.palette,palette).environment(\.colorScheme,dark ? .dark : .light)
                let host = NSHostingView(rootView:content); host.frame = NSRect(x:0,y:0,width:540,height:height)
                let window = NSWindow(contentRect:host.frame,styleMask:[.borderless],backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua); window.contentView = host; host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds)); host.cacheDisplay(in:host.bounds,to:bitmap)
                let data = try #require(bitmap.representation(using:.png,properties:[:]))
                let filename = name + (dark ? "-dark.png" : "-light.png"); try data.write(to:root.appendingPathComponent(filename))
                manifest.append(["file":filename,"sha256":SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined(),"width":540,"height":height,"fake_calls":f.base.spy.calls])
                window.contentView = nil
            }
        }
        f.model.reload(); try capture("loading"); try await f.settle()
        try capture("overview")
        try capture("queue",tab:"Очередь")
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.inspect(event); try await f.settle(); try capture("provenance")
        f.model.open(try #require(f.model.inspected?.sources.first)); try await f.settle(); try capture("checked-source")
        f.model.back(); f.model.dismissDetails(); try await f.settle()
        try capture("history",tab:"История")
        f.model.edit(event, retract: false)
        #expect(f.model.editForm?.valid == false)
        try capture("manual-unchanged", height: 820)
        f.model.editForm?.text = "Срок уточнён вручную"
        f.model.editForm?.earliest = f.base.day("2026-12-05")
        f.model.editForm?.latest = f.base.day("2026-12-05")
        try capture("manual-editor",height:820)
        f.model.reviewEdit()
        try await f.settle()
        _ = try #require(f.model.correction)
        try capture("manual-preview",height:1400)
        f.model.invalidateActions()
        #expect(f.model.correction == nil && f.model.editForm?.text == "Срок уточнён вручную")
        try capture("manual-return",height:820)
        f.model.editForm?.hasDecisionDate = true
        f.model.editForm?.decisionDate = f.base.day("2026-11-07")
        f.model.reviewEdit(); try await f.settle()
        _ = try #require(f.model.correction)
        f.model.publishCorrection(); try await f.settle()
        try capture("manual-receipt", height: 900)
        let revised = try #require(f.model.savedEntry?.event)
        #expect(revised.decisionDate == f.base.day("2026-11-07"))
        f.model.edit(revised, retract: false)
        f.model.editForm?.earliest = f.base.day("2026-12-08")
        f.model.editForm?.latest = f.base.day("2026-12-10")
        f.model.editForm?.hasDecisionDate = false
        f.model.reviewEdit(); try await f.settle()
        let comparison = try #require(f.model.correction)
        #expect(comparison.draft.statement.text == revised.statement.text)
        #expect(comparison.draft.statement.deadline?.earliest != revised.statement.deadline?.earliest)
        #expect(comparison.draft.decisionDate == nil)
        try capture("manual-date-preview", height: 920)
        f.model.publishCorrection(); try await f.settle()
        let shifted = try #require(f.model.savedEntry?.event)
        #expect(shifted.decisionDate == nil && shifted.statement.deadline?.latest == f.base.day("2026-12-10"))
        f.model.edit(revised, retract: false)
        f.model.editForm?.text = "Согласовать новый срок"
        #expect(!f.model.canReviewEdit && f.model.replacement?.id == shifted.id)
        try capture("manual-replaced", height: 980)
        f.model.applyToReplacement()
        #expect(f.model.editForm?.text == "Согласовать новый срок")
        #expect(f.model.editForm?.earliest == f.base.day("2026-12-08"))
        #expect(f.model.editForm?.hasDecisionDate == false)
        f.model.discardEdit()
        f.model.edit(shifted, retract: true)
        f.model.editForm?.text = "Планы изменились, срок согласуем заново"
        f.model.reviewEdit(); try await f.settle()
        #expect(f.model.correction?.draft.action == .retraction)
        try capture("manual-retract", height: 920)
        f.model.discardEdit()
        f.model.cancelAction(); try capture("cancelled")
        let consent = try await f.base.project("Согласие",policy:.askEveryTime)
        let consentDoc = try await f.base.document("Релиз на согласие 2026-12-05",owners:[consent])
        await f.worker.changed(); await f.worker.waitUntilIdle()
        try await f.open(consent)
        f.model.prepare(try await f.job(consentDoc.uuidString)); try await f.settle()
        #expect(f.model.request != nil)
        try capture("exact-context",height:2400)
        f.model.cancelAction(); try await f.settle()
        let shared = try await f.base.project("Совместная проверка", policy: .askEveryTime)
        let local = try await f.base.project("Только на Mac", policy: .localOnly)
        let restricted = try await f.base.document("Совместная приёмка 2026-12-11", owners: [shared, local])
        await f.worker.changed(); await f.worker.waitUntilIdle()
        try await f.open(shared)
        let denied = try await f.job(restricted.uuidString)
        #expect(denied.state == .denied)
        #expect(f.model.permissionOwners(for: denied) == [shared, local])
        #expect(f.model.deniedOwnerNames(for: denied) == ["Только на Mac"])
        #expect(f.model.request == nil)
        try capture("owner-denied", tab: "Очередь")
        try await f.open(empty); try capture("empty")
        try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys]).write(to:root.appendingPathComponent("render-manifest.json"))
        #expect(manifest.count == 36 && f.base.spy.calls == 1)
        await f.cleanup()
    }

    @Test func manualCorrectionAndRetractionKeepHistoryAndManualPrecedence() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        let original = try #require(f.model.heads.first?.entry.event)
        f.model.prepareCorrection(original,text:"Релиз подтверждён вручную",retract:false,earliest:f.base.day("2026-12-05"),latest:f.base.day("2026-12-05"),decision:nil)
        try await f.settle(); #expect(f.model.correction?.event.id == original.id && f.base.spy.calls == 1)
        f.model.publishCorrection(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        let manual = try #require(f.model.heads.first?.entry.event)
        #expect(manual.origin == .manual && f.model.heads.first?.head?.manualSelection == true)
        #expect(manual.statement.deadline?.earliest == f.base.day("2026-12-05") && manual.decisionDate == nil)
        f.model.prepareCorrection(manual,text:"Срок больше не действует",retract:true,earliest:nil,latest:nil,decision:nil)
        try await f.settle(); f.model.publishCorrection(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        let history = try await f.base.history.history(projectID:p)
        #expect(history.entries.contains { $0.event.id == original.id })
        let replaced = try #require(f.model.history.first { $0.id == original.id })
        #expect(replaced.replaced && !replaced.canAmend && !replaced.needsSourceCheck)
        #expect(f.model.history.allSatisfy { !$0.canAmend })
        #expect(history.entries.contains { $0.event.action == .retraction && $0.event.origin == .manual })
        #expect(f.model.heads.allSatisfy { !$0.usable })
        #expect(f.base.spy.calls == 1)
        await f.cleanup()
    }

    @Test func manualPreviewCASRejectsJournalChangeInsteadOfOverwritingIt() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        let doc = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        let original = try #require(f.model.heads.first?.entry.event)
        f.model.edit(original, retract: false)
        f.model.editForm?.text = "Старое подготовленное исправление"
        f.model.editForm?.hasDecisionDate = true
        f.model.editForm?.decisionDate = f.base.day("2026-12-01")
        f.model.reviewEdit()
        try await f.settle(); #expect(f.model.correction != nil)
        let hit = try await f.base.hit(doc.uuidString,project:p), lease = try await f.base.history.begin(projectID:p,producerKey:"external",hits:[hit])
        _ = try await f.base.history.publish([.init(statement:.init(subject:"other",kind:.agreement,conditions:[:],text:"Новая версия"),evidenceChunkIDs:[hit.id])],lease:lease)
        f.model.publishCorrection(); try await f.settle()
        let events = try await f.base.history.history(projectID:p)
        #expect(events.entries.count == 2 && !events.entries.contains { $0.event.statement.text == "Старое подготовленное исправление" })
        #expect(f.model.correction == nil && f.model.stale)
        #expect(f.model.editForm?.text == "Старое подготовленное исправление")
        #expect(f.model.editForm?.decisionDate == f.base.day("2026-12-01"))
        f.model.reviewEdit()
        #expect(f.model.correction == nil && !f.model.busy)
        f.model.reload()
        try await f.settle()
        #expect(f.model.editForm?.event.id == original.id)
        f.model.editForm?.text = "Проверили новую версию"
        f.model.reviewEdit()
        try await f.settle()
        #expect(f.model.correction?.draft.statement.text == "Проверили новую версию")
        f.model.publishCorrection()
        try await f.settle()
        #expect(f.model.editForm == nil && f.model.correction == nil)
        let saved = try await f.base.history.history(projectID:p)
        #expect(saved.entries.filter { $0.event.statement.text == "Проверили новую версию" }.count == 1)
        await f.cleanup()
    }

    @Test func supersededFactCannotAcquireAnotherCorrectionOrHideItsReplacement() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        let doc = try await f.base.document(owners:[p])
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        let previous = try #require(f.model.heads.first?.entry.event)
        f.model.edit(previous, retract: false)
        f.model.editForm?.text = "Уточнить на встрече"
        f.model.editForm?.earliest = f.base.day("2026-12-18")
        f.model.editForm?.latest = f.base.day("2026-12-18")
        let hit = try await f.base.hit(doc.uuidString, project: p)
        let lease = try await f.base.history.begin(projectID: p, producerKey: "background", hits: [hit])
        let newer = MemoryDraft(statement: .init(subject: previous.statement.subject,
            kind: previous.statement.kind, conditions: previous.statement.conditions, text: "Новый срок 9 декабря",
            deadline: .init(earliest: f.base.day("2026-12-09"), latest: f.base.day("2026-12-09"))),
            evidenceChunkIDs: [hit.id], links: [.init(targetID: previous.id, kind: .replaces)])
        let current = try #require(try await f.base.history.publish([newer], lease: lease).eventIDs.first)
        f.model.reload(); try await f.settle()
        #expect(f.model.heads.contains { $0.id == current && $0.usable })
        await #expect(throws: ProjectMemoryError.stale) {
            try await f.base.history.beginCorrection(eventID: previous.id, intentID: UUID())
        }
        f.model.reviewEdit(); try await f.settle()
        #expect(f.model.correction == nil)
        f.model.publishCorrection(); try await f.settle()
        #expect(f.model.editForm?.text == "Уточнить на встрече")
        #expect(f.model.heads.contains { $0.id == current && $0.usable })
        let history = try await f.base.history.history(projectID: p)
        #expect(history.entries.count == 2)
        #expect(f.model.replacement?.id == current)
        f.model.applyToReplacement()
        #expect(f.model.editForm?.event.id == current && f.model.correction == nil)
        #expect(f.model.editForm?.earliest == f.base.day("2026-12-18"))
        f.model.reviewEdit(); try await f.settle()
        #expect(f.model.correction?.event.id == current)
        f.model.publishCorrection(); try await f.settle()
        #expect(f.model.heads.filter(\.usable).map(\.entry.event.statement.text) == ["Уточнить на встрече"])
        await f.cleanup()
    }

    @Test func savingAFilteredFactLeavesItsUpdatedVersionVisible() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners: [p])
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        f.model.filter = "2026-11-26"
        let original = try #require(f.model.visibleHeads.first?.entry.event)
        f.model.edit(original, retract: false)
        f.model.editForm?.text = "Срок уточнён вручную"
        f.model.editForm?.earliest = f.base.day("2026-12-05")
        f.model.editForm?.latest = f.base.day("2026-12-05")
        f.model.reviewEdit(); try await f.settle()
        _ = try #require(f.model.correction)
        f.model.publishCorrection(); try await f.settle()
        #expect(f.model.filter.isEmpty)
        let saved = try #require(f.model.savedEntry)
        #expect(saved.event.statement.text == "Срок уточнён вручную")
        f.model.inspect(saved.event)
        try await f.settle()
        #expect(f.model.inspected != nil)
        f.model.dismissDetails()
        #expect(f.model.visibleHeads.contains {
            $0.usable && $0.entry.event.statement.text == "Срок уточнён вручную" &&
            $0.entry.event.statement.deadline?.latest == f.base.day("2026-12-05")
        })
        await f.cleanup()
    }

    @Test func draftReturnsOnlyInTheOriginalWindowAndProjectWithoutApproval() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), other = try await f.base.project("Юг")
        _ = try await f.base.document(owners: [p])
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        let drafts = MemoryEditDrafts()
        f.model.drafts = drafts
        let target = try #require(f.model.heads.first?.entry.event)
        f.model.edit(target, retract: false)
        f.model.editForm?.text = "Черновик к обсуждению"
        f.model.editForm?.hasDecisionDate = true
        f.model.editForm?.decisionDate = f.base.day("2026-11-09")
        f.model.reviewEdit(); try await f.settle()
        _ = try #require(f.model.correction)
        f.model.close()
        #expect(f.model.editForm == nil && f.model.correction == nil)

        func reopen(_ id: UUID, _ shelf: MemoryEditDrafts) async throws -> ProjectMemoryPanelModel {
            let m = ProjectMemoryPanelModel(store: f.base.store, worker: f.worker,
                meetingsRoot: f.base.root.appendingPathComponent("meetings"),
                documentsRoot: f.base.root.appendingPathComponent("copies"), projectID: id, enabled: false)
            f.track(m)
            m.drafts = shelf
            m.start()
            try await f.settle(m)
            return m
        }
        let foreignProject = try await reopen(other, drafts)
        #expect(foreignProject.editForm == nil)
        foreignProject.close()
        let foreignWindow = try await reopen(p, MemoryEditDrafts())
        #expect(foreignWindow.editForm == nil)
        foreignWindow.close()
        let same = try await reopen(p, drafts)
        #expect(same.correction == nil && same.editForm?.text == "Черновик к обсуждению")
        #expect(same.editForm?.decisionDate == f.base.day("2026-11-09"))
        same.publishCorrection()
        #expect(!same.busy)
        #expect(try await f.base.history.history(projectID: p).entries.count == 1)
        same.discardEdit(); same.close()
        let discarded = try await reopen(p, drafts)
        #expect(discarded.editForm == nil)
        discarded.close()
        await f.cleanup()
    }

    @Test func transferringOneDeadlineBoundaryCannotUndoAnIndependentChangeToTheOther() async throws {
        for changingStart in [true, false] {
            let f = try MemoryPanelFixture(), p = try await f.base.project()
            _ = try await f.base.document(owners: [p])
            await f.worker.start(); await f.worker.waitUntilIdle()
            try await f.open(p)
            let before = try #require(f.model.heads.first?.entry.event)
            let from = f.base.day("2026-12-04"), to = f.base.day("2026-12-08")
            let shiftedStart = f.base.day("2026-12-05"), shiftedEnd = f.base.day("2026-12-12")
            func replace(_ event: MemoryEvent, start: Date, end: Date) async throws {
                let lease = try await f.base.history.beginCorrection(eventID: event.id, intentID: UUID())
                let draft = MemoryDraft(statement: .init(subject: event.statement.subject, kind: .deadline,
                    conditions: event.statement.conditions, text: "Проверка оплаты",
                    deadline: .init(earliest: start, latest: end)), evidenceChunkIDs: Set(event.evidenceChunkIDs))
                _ = try await f.base.history.publish([draft], lease: lease)
            }
            try await replace(before, start: from, end: to)
            f.model.reload(); try await f.settle()
            let old = try #require(f.model.heads.first?.entry.event)
            let drafts = MemoryEditDrafts()
            f.model.drafts = drafts
            f.model.edit(old, retract: false)
            if changingStart { f.model.editForm?.earliest = shiftedStart }
            else { f.model.editForm?.latest = shiftedEnd }
            f.model.close()
            try await replace(old, start: changingStart ? from : shiftedStart, end: changingStart ? shiftedEnd : to)
            f.model.start(); try await f.settle()
            #expect(!f.model.canReviewEdit && f.model.replacement != nil)
            f.model.applyToReplacement()
            #expect(f.model.editForm?.earliest == shiftedStart)
            #expect(f.model.editForm?.latest == shiftedEnd)
            #expect(f.model.correction == nil)
            f.model.reviewEdit()
            try await f.settle()
            let preview = try #require(f.model.correction)
            #expect(preview.draft.statement.deadline?.earliest == shiftedStart)
            #expect(preview.draft.statement.deadline?.latest == shiftedEnd)
            #expect(try await f.base.history.history(projectID: p).entries.count == 3)
            await f.cleanup()
        }
    }

    @Test func reopeningAReplacedDraftRequiresAComparisonAndKeepsOnlyReviewedFields() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners: [p])
        await f.worker.start(); await f.worker.waitUntilIdle()
        try await f.open(p)
        let drafts = MemoryEditDrafts()
        f.model.drafts = drafts
        let old = try #require(f.model.heads.first?.entry.event)
        f.model.edit(old, retract: false)
        f.model.editForm?.text = "Проверю новые сроки"
        f.model.close()
        let lease = try await f.base.history.beginCorrection(eventID: old.id, intentID: UUID())
        let newDate = f.base.day("2026-12-15")
        let version = MemoryDraft(statement: .init(subject: old.statement.subject, kind: .deadline,
            conditions: old.statement.conditions, text: "Изменение во втором окне",
            deadline: .init(earliest: newDate, latest: newDate)), evidenceChunkIDs: Set(old.evidenceChunkIDs))
        let newID = try #require(try await f.base.history.publish([version], lease: lease).eventIDs.first)
        f.model.start()
        try await f.settle()
        #expect(f.model.editForm?.text == "Проверю новые сроки")
        #expect(!f.model.canReviewEdit && f.model.correction == nil)
        #expect(f.model.replacement?.id == newID)
        f.model.applyToReplacement()
        #expect(f.model.editForm?.text == "Проверю новые сроки")
        #expect(f.model.editForm?.earliest == newDate)
        #expect(f.model.editForm?.event.id == newID && f.model.correction == nil)
        #expect(try await f.base.history.history(projectID: p).entries.count == 2)
        await f.cleanup()
    }

    @Test(arguments: [false, true], [false, true])
    func aMeetingEditedTwiceDuringNavigationCanOnlyResumeAgainstTheCurrentHead(retracted: Bool, deadline: Bool) async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        try await f.base.meeting("shared", text: deadline ? "Релиз 2026-12-05" : "Проверим дату релиза", owners: [p])
        await f.worker.start(); await f.worker.waitUntilIdle()
        let drafts = MemoryEditDrafts()
        f.model.drafts = drafts
        try await f.open(p)
        let original = try #require(f.model.heads.first?.entry.event)
        #expect(original.statement.kind == (deadline ? .deadline : .agreement))
        f.model.edit(original, retract: false)
        f.model.editForm?.text = "Проверю договорённость с заказчиком"
        f.model.close()

        // The same window can reach this history through a meeting, with a
        // different draft key. Publish twice without changing the transcript.
        let meeting = ProjectMemoryPanelModel(store: f.base.store, worker: f.worker,
            meetingsRoot: f.base.root.appendingPathComponent("meetings"),
            documentsRoot: f.base.root.appendingPathComponent("copies"), meetingID: "shared")
        f.track(meeting)
        meeting.drafts = drafts
        meeting.start(); try await f.settle(meeting)
        if meeting.projectID == nil { meeting.projectID = p; try await f.settle(meeting) }
        #expect(meeting.editForm == nil)
        var last = original
        for index in 1...2 {
            let retire = retracted && index == 2
            let day = f.base.day(index == 1 ? "2026-12-12" : "2026-12-21")
            meeting.prepareCorrection(last, text: retire ? "Срок отозван" : "Поправка \(index)", retract: retire,
                earliest: retire || !deadline ? nil : day, latest: retire || !deadline ? nil : day,
                decision: retire || deadline ? nil : day)
            try await f.settle(meeting)
            #expect(meeting.correction?.event.id == last.id)
            meeting.publishCorrection()
            try await f.settle(meeting); await f.worker.waitUntilIdle()
            meeting.reload(); try await f.settle(meeting)
            if !retire {
                let changed = try #require(meeting.heads.first?.entry.event)
                #expect(changed.id != last.id)
                last = changed
            }
        }
        meeting.close()
        f.model.start(); try await f.settle()
        #expect(!f.model.canReviewEdit && f.model.correction == nil)
        if retracted {
            #expect(f.model.editForm == nil && f.model.replacement == nil)
        } else {
            #expect(f.model.editForm?.text == "Проверю договорённость с заказчиком")
            #expect(f.model.replacement?.id == last.id)
            f.model.reviewEdit()
            #expect(f.model.correction == nil)
            f.model.applyToReplacement()
            #expect(f.model.editForm?.event.id == last.id)
            #expect(f.model.editForm?.text == "Проверю договорённость с заказчиком")
            if deadline {
                #expect(f.model.editForm?.earliest == f.base.day("2026-12-21"))
                #expect(f.model.editForm?.latest == f.base.day("2026-12-21"))
            } else {
                #expect(f.model.editForm?.hasDecisionDate == true)
                #expect(f.model.editForm?.decisionDate == f.base.day("2026-12-21"))
            }
            #expect(f.model.correction == nil)
        }
        #expect(try await f.base.history.history(projectID: p).entries.count == 3)
        await f.cleanup()
    }

    @Test func sharedMeetingKeepsIndependentProjectDraftsAndChecksTheFileBeforeRestoring() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(), q = try await f.base.project("Юг")
        let meetings = f.base.root.appendingPathComponent("meetings")
        try await f.base.meeting("shared", text: "Обсудили смету", owners: [p, q])
        let panel = ProjectMemoryPanelModel(store: f.base.store, worker: f.worker, meetingsRoot: meetings,
                                          documentsRoot: f.base.root.appendingPathComponent("copies"), meetingID: "shared")
        let drafts = MemoryEditDrafts()
        f.track(panel)
        panel.drafts = drafts
        await f.worker.start(); await f.worker.waitUntilIdle()
        panel.start(); try await f.settle(panel)
        #expect(panel.allowedProjects == [p, q])
        for (id, text) in [(p, "Северный черновик"), (q, "Южный черновик")] {
            panel.projectID = id
            try await f.settle(panel)
            #expect(panel.editForm == nil)
            let entry = try #require(panel.heads.first?.entry.event)
            panel.edit(entry, retract: false)
            panel.editForm?.text = text
            panel.reviewEdit()
            try await f.settle(panel)
            _ = try #require(panel.correction)
        }
        for (id, text) in [(p, "Северный черновик"), (q, "Южный черновик")] {
            panel.projectID = id
            try await f.settle(panel)
            #expect(panel.editForm?.text == text && panel.editForm?.event.projectID == id)
            #expect(panel.correction == nil)
        }
        try FileManager.default.removeItem(at: meetings.appendingPathComponent("shared/transcript.json"))
        panel.projectID = p
        try await f.settle(panel)
        #expect(panel.editForm == nil && panel.correction == nil)
        #expect(panel.heads.allSatisfy { !$0.usable })
        panel.close()
        await f.cleanup()
    }

    @Test func memoryLabelsDoNotExposeStorageKeysAsTitles() {
        let id = UUID().uuidString
        let doc = EmbeddingSourceKey(kind: .document, externalID: id)
        let call = EmbeddingSourceKey(kind: .meeting, externalID: "audio-123")
        #expect(ProjectMemoryPanel.sourceLabel(doc, id, UUID().uuidString, "Регламент.txt") == "Регламент.txt")
        #expect(ProjectMemoryPanel.sourceLabel(doc, " ", nil, id) == "Документ")
        #expect(ProjectMemoryPanel.sourceLabel(call, "audio-123") == "Встреча")
        #expect(ProjectMemoryPanel.sourceLabel(call, "  Обсуждение сметы  ", "версия 1") == "Обсуждение сметы")
    }

    @Test func unchangedEditCannotCreateAnotherVersionOrManualPriority() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners: [p])
        await f.worker.start()
        await f.worker.waitUntilIdle()
        try await f.open(p)
        let event = try #require(f.model.heads.first?.entry.event)
        let initialVersion = try await f.base.store.memoryPanelStamp()
        f.model.edit(event, retract: false)
        #expect(f.model.editForm?.valid == false)
        f.model.reviewEdit()
        try await f.settle()
        #expect(f.model.correction == nil)
        f.model.publishCorrection()
        try await f.settle()
        #expect(f.model.savedID == nil)
        #expect(f.model.heads.first?.id == event.id)
        #expect(try await f.base.store.memoryPanelStamp() == initialVersion)
        f.model.edit(event, retract: false)
        f.model.editForm?.text = "  \(event.statement.text)\n"
        let date = try #require(event.statement.deadline?.earliest)
        f.model.editForm?.earliest = date.addingTimeInterval(3_600)
        #expect(f.model.editForm?.hasChanges == false)
        #expect(f.model.editForm?.valid == false)
        f.model.editForm?.text = event.statement.text + " Подтверждено."
        f.model.editForm?.earliest = date
        #expect(f.model.editForm?.valid == true)
        f.model.edit(event, retract: true)
        f.model.editForm?.text = "   "
        #expect(f.model.editForm?.valid == false)
        f.model.editForm?.text = "Срок не действует."
        #expect(f.model.editForm?.valid == true)
        await f.cleanup()
    }

    @Test func runningPanelPersistsTwoDateChangesOnceIncludingRemovedDecision() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners: [p])
        await f.worker.start()
        await f.worker.waitUntilIdle()
        try await f.open(p)
        f.model.start()
        try await f.settle()
        let original = try #require(f.model.heads.first?.entry.event)
        let day = f.base.day("2026-11-03")
        var current = original
        for (end, known) in [("2026-12-05", true), ("2026-12-09", false)] {
            f.model.edit(current, retract: false)
            f.model.editForm?.earliest = f.base.day("2026-12-04")
            f.model.editForm?.latest = f.base.day(end)
            f.model.editForm?.hasDecisionDate = known
            f.model.editForm?.decisionDate = day
            f.model.reviewEdit(); try await f.settle()
            let preview = try #require(f.model.correction)
            #expect(preview.event.id == current.id)
            #expect(preview.draft.statement.text == original.statement.text)
            #expect(preview.draft.decisionDate == (known ? day : nil))
            f.model.publishCorrection()
            f.model.publishCorrection()
            try await f.settle()
            let saved = try #require(f.model.savedEntry?.event)
            #expect(saved.id != current.id && saved.statement.deadline?.latest == f.base.day(end))
            #expect(saved.decisionDate == (known ? day : nil))
            #expect(f.model.visibleHeads.filter(\.usable).map(\.id) == [saved.id])
            current = saved
        }
        await f.worker.waitUntilIdle()
        let history = try await f.base.history.history(projectID: p)
        #expect(history.entries.count == 3 && history.entries.first?.event.id == current.id)
        #expect(f.base.spy.calls == 1)
        await f.cleanup()
    }

    @Test func fragmentCountsUseRussianWordEndings() {
        for (n, label) in [(1, "1 фрагмент"), (2, "2 фрагмента"), (5, "5 фрагментов"),
                           (11, "11 фрагментов"), (14, "14 фрагментов"),
                           (21, "21 фрагмент"), (102, "102 фрагмента"), (111, "111 фрагментов")] {
            #expect(ProjectMemoryPanel.counted(n, "фрагмент", "фрагмента", "фрагментов") == label)
        }
    }

    @Test func previewBackKeepsInputButSwitchingProjectOrClosingDropsIt() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners:[p])
        await f.worker.start()
        await f.worker.waitUntilIdle()
        try await f.open(p)
        let original = try #require(f.model.heads.first?.entry.event)
        f.model.edit(original, retract: true)
        f.model.editForm?.text = "Требования изменились"
        f.model.reviewEdit()
        try await f.settle()
        #expect(f.model.correction != nil)
        f.model.invalidateActions()
        #expect(f.model.correction == nil && f.model.editForm?.text == "Требования изменились")
        f.model.publishCorrection()
        #expect(!f.model.busy)
        f.model.projectID = nil
        #expect(f.model.editForm == nil)
        try await f.open(p)
        f.model.edit(original, retract: false)
        #expect(f.model.editForm != nil)
        f.model.close()
        #expect(f.model.editForm == nil)
        let events = try await f.base.history.history(projectID:p)
        #expect(!events.entries.contains { $0.event.action == .retraction })
        await f.cleanup()
    }

    @Test func manualDateOnlyControlsPersistCanonicalCivilDaysWithoutImportDateSubstitution() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project()
        _ = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); await f.worker.stop(); try await f.open(p)
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.prepareCorrection(event,text:"Срок подтверждён пользователем",retract:false,
            earliest:f.base.day("2026-12-05").addingTimeInterval(20*3600),latest:f.base.day("2026-12-05").addingTimeInterval(22*3600),decision:f.base.day("2026-11-20").addingTimeInterval(17*3600))
        try await f.settle()
        #expect(f.model.correction?.draft.statement.deadline?.earliest == f.base.day("2026-12-05"))
        #expect(f.model.correction?.draft.decisionDate == f.base.day("2026-11-20"))
        f.model.publishCorrection(); try await f.settle()
        let stored = try #require(try await f.base.history.history(projectID:p).entries.first?.event)
        #expect(stored.origin == .manual && stored.decisionDate == f.base.day("2026-11-20"))
        #expect(stored.statement.deadline?.latest == f.base.day("2026-12-05") && stored.sources.allSatisfy { $0.sourceDate == nil })
        #expect(f.base.spy.calls == 1)
        await f.cleanup()
    }

    @Test func exactConsentUsesRealQueueAndSourceOpensCheckedSnapshotWithoutPlayer() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime)
        let doc = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        f.model.prepare(try await f.job(doc.uuidString)); try await f.settle()
        let request = try #require(f.model.request)
        #expect(request.approvalProjectIDs == [p] && request.fragments.count == 1 && f.base.spy.calls == 0)
        f.model.send(); try await f.settle(); await f.worker.waitUntilIdle()
        #expect(f.base.spy.calls == 1 && f.base.spy.payload == request.payload)
        #expect(try await f.job(doc.uuidString).completeCoverage)
        f.model.send(); #expect(f.base.spy.calls == 1)
        let event = try #require(f.model.heads.first?.entry.event)
        f.model.inspect(event); try await f.settle()
        let source = try #require(f.model.inspected?.sources.first)
        f.model.open(source); try await f.settle()
        #expect(f.model.destination?.hit.chunk == source.chunk)
        #expect(f.model.destination?.chunks.contains(source.chunk) == true)
        f.model.back(); #expect(f.model.destination == nil)
        await f.cleanup()
    }

    @Test func allOwnerDenialCannotBeOverriddenAndFreshPreviewRequiredAfterPolicyChange() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime), q = try await f.base.project("Приватный",policy:.localOnly)
        let doc = try await f.base.document(owners:[p,q]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        #expect(f.model.queue.jobs.allSatisfy { $0.projectID == p && $0.state == .denied })
        f.model.prepare(try await f.job(doc.uuidString)); try await f.settle(); f.model.send()
        #expect(f.base.spy.calls == 0 && f.model.request == nil)
        try await f.base.store.setCloudPolicy(.askEveryTime,for:q); await f.worker.changed(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        f.model.prepare(try await f.job(doc.uuidString)); try await f.settle()
        #expect(f.model.request?.ownerProjectIDs == [p,q] && f.model.request?.approvalProjectIDs == [p,q])
        try await f.base.store.setCloudPolicy(.localOnly,for:q)
        f.model.send(); try await f.settle()
        #expect(f.base.spy.calls == 0)
        await f.cleanup()
    }

    @Test func queryProjectAndFileChangesFencePreparedActionsWithoutTransport() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime), q = try await f.base.project("Пустой")
        let doc = try await f.base.document(owners:[p]); await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        f.model.prepare(try await f.job(doc.uuidString)); try await f.settle(); f.model.filter = "новый фильтр"; f.model.send()
        #expect(f.model.request == nil && f.base.spy.calls == 0)
        f.model.filter = ""; f.model.prepare(try await f.job(doc.uuidString)); try await f.settle()
        try await f.open(q); f.model.send(); #expect(f.base.spy.calls == 0 && f.model.heads.isEmpty)
        try await f.open(p); f.model.prepare(try await f.job(doc.uuidString)); try await f.settle()
        let request = try #require(f.model.request), version = try #require(request.fragments.first?.source.document)
        let url = try await f.base.importer.fileURL(for:version)
        try Data("Изменено на диске".utf8).write(to:url,options:.atomic)
        f.model.send(); try await f.settle()
        #expect(f.base.spy.calls == 0 && f.model.request == nil)
        await f.cleanup()
    }

    @Test func lateNoncooperativeSendCannotPublishAfterProjectSwitch() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime), q = try await f.base.project("Пустой")
        let doc = try await f.base.document(owners:[p]), entered = IndexGate(), release = IndexGate()
        let original = f.base.spy.afterAttempt
        f.releaseOnFinish(release)
        f.base.spy.afterAttempt = { attempt in try await original?(attempt); await entered.signal(); await release.wait() }
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        let pending = try await f.job(doc.uuidString)
        f.model.prepare(pending); try await f.settle()
        #expect(!f.model.isSending(pending))
        f.model.send(); await entered.wait()
        #expect(f.model.isSending(pending) && !f.model.canSend)
        f.model.projectID = q; await release.signal(); try await f.settle(); await f.worker.waitUntilIdle()
        #expect(!f.model.isSending(pending))
        #expect(f.model.projectID == q && f.model.request == nil && f.model.heads.isEmpty)
        #expect(try await f.base.history.history(projectID:p).entries.isEmpty)
        #expect(f.base.spy.calls == 1)
        await f.cleanup()
    }

    @Test func oldSenderCannotCancelNewerRetryAndConsentIsSingleUse() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime)
        let doc = try await f.base.document(owners:[p]), entered = IndexGate(), release = IndexGate(), original = f.base.spy.afterAttempt
        f.releaseOnFinish(release)
        f.base.spy.afterAttempt = { i in try await original?(i); if f.base.spy.calls == 1 { await entered.signal(); await release.wait() } }
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        f.model.prepare(try await f.job(doc.uuidString)); try await f.settle(); f.model.send(); await entered.wait()
        let old = try await f.job(doc.uuidString)
        await f.worker.cancel(old.sequence); await f.worker.retry(old.sequence)
        let newer = try await f.job(doc.uuidString)
        #expect(!f.model.isSending(newer))
        f.model.close()
        for _ in 0..<10 { await Task.yield() }
        let stillNewer = try await f.job(doc.uuidString)
        #expect(stillNewer.generation == newer.generation && stillNewer.state != .cancelled)
        await release.signal()
        // Explicit approval is owned by its caller, not the background drain
        // handle. Observe the durable resumed state after the old caller joins.
        let deadline = ContinuousClock.now + .seconds(8)
        while try await f.job(doc.uuidString).state != .needsConsent {
            guard ContinuousClock.now < deadline else { throw MemoryQueueError.busy }
            try await Task.sleep(for:.milliseconds(5))
        }
        #expect(f.base.spy.calls == 1)
        #expect(try await f.base.history.history(projectID:p).entries.isEmpty)
        await f.cleanup()
    }

    @Test func closingOldPanelDoesNotDiscardAnotherPanelsExactPreview() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime), q = try await f.base.project("Другой",policy:.askEveryTime)
        let a = try await f.base.document(owners:[p]), b = try await f.base.document("Релиз 2026-12-05",owners:[q])
        await f.worker.start(); await f.worker.waitUntilIdle(); try await f.open(p)
        f.model.prepare(try await f.job(a.uuidString)); try await f.settle(); let old = try #require(f.model.request)
        let other = ProjectMemoryPanelModel(store:f.base.store,worker:f.worker,meetingsRoot:f.base.root.appendingPathComponent("meetings"),documentsRoot:f.base.root.appendingPathComponent("copies"),projectID:q)
        f.track(other)
        other.reload(); try await f.settle(other)
        other.prepare(try #require(other.queue.jobs.first { $0.source.externalID == b.uuidString })); try await f.settle(other)
        let current = try #require(other.request)
        #expect(old.id != current.id && f.worker.hasPreview(current.id) && other.canSend)
        f.model.close(); for _ in 0..<5 { await Task.yield() }
        #expect(f.worker.hasPreview(current.id))
        other.send(); try await f.settle(other); await f.worker.waitUntilIdle()
        #expect(f.base.spy.calls == 1 && f.base.spy.payload == current.payload)
        #expect(try await f.base.store.memoryQueueSnapshot(projectID:p).jobs.first?.completedChunks == 0)
        other.close(); await f.cleanup()
    }

    @Test func meetingAssignmentAndConfigurationInvalidateScopeAndPendingConsent() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime), q = try await f.base.project("Другой",policy:.askEveryTime)
        try await f.base.meeting("current",text:"Релиз 2026-11-26",owners:[p])
        let center = NotificationCenter(), configuration = PassthroughSubject<(Bool,String),Never>()
        let panel = ProjectMemoryPanelModel(store:f.base.store,worker:f.worker,meetingsRoot:f.base.root.appendingPathComponent("meetings"),documentsRoot:f.base.root.appendingPathComponent("copies"),meetingID:"current",center:center,configuration:configuration.eraseToAnyPublisher())
        f.track(panel)
        await f.worker.start(); await f.worker.waitUntilIdle(); panel.start(); try await f.settle(panel)
        #expect(panel.projectID == p && panel.allowedProjects == [p])
        try await f.base.store.assignMeeting("current",to:[q]); await f.worker.changed(); await f.worker.waitUntilIdle()
        KnowledgeIndexEvents.post(.projects,center:center)
        let deadline = ContinuousClock.now + .seconds(8)
        while panel.projectID != q || panel.loading {
            guard ContinuousClock.now < deadline else { throw MemoryQueueError.busy }; try await Task.sleep(for:.milliseconds(5))
        }
        #expect(panel.allowedProjects == [q] && panel.queue.jobs.allSatisfy { $0.projectID == q })
        panel.prepare(try #require(panel.queue.jobs.first)); try await f.settle(panel); let request = try #require(panel.request)
        configuration.send((false,"Новая модель")); try await f.settle(panel); panel.send()
        #expect(!panel.enabled && panel.provider == "Новая модель" && panel.request == nil && f.base.spy.calls == 0)
        for _ in 0..<5 { await Task.yield() }
        #expect(!f.worker.hasPreview(request.id))
        panel.close(); await f.cleanup()
    }

    @Test func actualQueuePartialFailureRetryInsufficientAndNativeStateRenders() async throws {
        let f = try MemoryPanelFixture(), p = try await f.base.project(policy:.askEveryTime)
        let folder = f.base.root.appendingPathComponent("meetings/long")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let segments = (0..<25).map { ["start":Double($0*20),"end":Double($0*20+10),"text":"Релиз LONG_\($0)"] as [String:Any] }
        try JSONSerialization.data(withJSONObject:["meetingId":"long","segments":segments]).write(to:folder.appendingPathComponent("transcript.json"))
        _ = try await MeetingEmbeddingSnapshotReader(root:f.base.root.appendingPathComponent("meetings")).synchronize(meetingID:"long",store:f.base.store)
        try await f.base.store.assignMeeting("long",to:[p]); try await f.base.finishIndex()
        await f.worker.start(); await f.worker.waitUntilIdle(); f.model.start(); try await f.open(p)
        let library = ProjectLibrary(store:f.base.store); await library.reload()
        var manifest:[[String:Any]] = []
        func capture(_ name:String) throws {
            guard let output = ProcessInfo.processInfo.environment["GOLOS_MEET_RENDER_MEMORY_PANEL"], !output.isEmpty else { return }
            let root = URL(fileURLWithPath:output); try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            for dark in [false,true] {
                let content = ProjectMemoryPanel(model:f.model,initialTab:"Очередь").environmentObject(library).frame(width:420,height:1200)
                    .environment(\.palette,dark ? .dark : .light).environment(\.colorScheme,dark ? .dark : .light)
                let host = NSHostingView(rootView:content); host.frame = NSRect(x:0,y:0,width:420,height:1200)
                let window = NSWindow(contentRect:host.frame,styleMask:[.borderless],backing:.buffered,defer:false)
                window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua); window.contentView = host; host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in:host.bounds)); host.cacheDisplay(in:host.bounds,to:bitmap)
                let data = try #require(bitmap.representation(using:.png,properties:[:])), file = name + (dark ? "-dark.png" : "-light.png")
                try data.write(to:root.appendingPathComponent(file)); window.contentView = nil
                manifest.append(["file":file,"sha256":SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined(),"fake_calls":f.base.spy.calls])
            }
        }
        f.model.prepare(try await f.job("long")); try await f.settle(); f.model.send(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        #expect(try await f.job("long").completedChunks == 12 && f.base.spy.calls == 1)
        try capture("partial-consent")
        let entered = IndexGate(), release = IndexGate(), original = f.base.spy.afterAttempt
        f.releaseOnFinish(release)
        f.base.spy.afterAttempt = { i in try await original?(i); await entered.signal(); await release.wait() }
        f.base.spy.failure = URLError(.notConnectedToInternet)
        f.model.prepare(try await f.job("long")); try await f.settle(); f.model.send(); await entered.wait()
        let displayed = try #require(f.model.queue.jobs.first { $0.source.externalID == "long" })
        #expect(f.model.isSending(displayed) && !f.model.canSend)
        try capture("working")
        await release.signal(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        #expect(!f.model.isSending(displayed))
        #expect(try await f.job("long").state == .failed && f.base.spy.calls == 2)
        try capture("network-error")
        f.base.spy.failure = nil
        f.base.spy.afterAttempt = { _ in f.base.spy.reply = try f.base.response([],insufficient:true) }
        f.model.retry(try await f.job("long")); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        for _ in 0..<2 {
            f.model.prepare(try await f.job("long")); try await f.settle(); f.model.send(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        }
        #expect(try await f.job("long").state == .insufficient && f.base.spy.calls == 4)
        try capture("insufficient")
        try await f.base.meeting("cancel",text:"Релиз CANCEL",owners:[p]); await f.worker.changed(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        f.model.cancel(try await f.job("cancel")); try await f.settle()
        #expect(try await f.job("cancel").state == .cancelled)
        try capture("cancelled-job")
        _ = try await f.base.document("Релиз ждёт индекса",owners:[p],ready:false)
        await f.worker.changed(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle(); try capture("waiting-index")
        try await f.base.meeting("cap",text:"Релиз 2026-11-26",owners:[p]); let h = try await f.base.hit("cap",project:p)
        for i in 0..<8 {
            let lease = try await f.base.history.begin(projectID:p,producerKey:"cap-\(i)",hits:[h])
            _ = try await f.base.history.publish((0..<32).map { _ in .init(statement:.init(subject:"release:sever",kind:.deadline,conditions:["environment":"production"],text:"Релиз 2026-11-26",deadline:.init(earliest:f.base.day("2026-11-26"),latest:f.base.day("2026-11-26"))),evidenceChunkIDs:[h.id]) },lease:lease)
        }
        f.base.spy.afterAttempt = original
        await f.worker.changed(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        f.model.prepare(try await f.job("cap")); try await f.settle(); f.model.send(); try await f.settle(); await f.worker.waitUntilIdle(); f.model.reload(); try await f.settle()
        #expect(try await f.job("cap").state == .limited && f.base.spy.calls == 5)
        try capture("limited")
        if let output = ProcessInfo.processInfo.environment["GOLOS_MEET_RENDER_MEMORY_PANEL"], !output.isEmpty {
            try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output).appendingPathComponent("queue-render-manifest.json"))
            #expect(manifest.count == 14)
        }
        await f.cleanup()
    }
}
