import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class AutomationFlowTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_797_800_000)
  private func setup(_ url: URL? = nil) -> Library {
    let l = Library(location: url)
    let p = Model.empty(name: "Секретный контур")
    l.projects = [p, Model.empty(name: p.name)]
    for item in l.projects { l.wire(item) }
    p.meetings = [.init(name: "Архив", text: "02:30 Яна — Отправлю архив.", date: now.addingTimeInterval(-300))]
    p.work = [.init(id: 7, name: "Контрольное поручение", stage: .done)]
    return l
  }
  private var entry: Minutes {
    Minutes(name: "СЕКРЕТ", text: "01:15 Лев — Подготовлю смету.\n01:32 Мария — Согласую протокол.", date: now.addingTimeInterval(1))
  }
  private func enable(_ m: Model) async throws {
    let preview = try await m.previewAutomation(.meeting, now: now)
    XCTAssertEqual(preview.report.missing, 1)
    XCTAssertTrue(m.automation.rules.isEmpty)
    XCTAssertEqual(m.work.count, 1)
    try await m.enableAutomation(preview, at: now)
  }

  func testPreviewJournalRestoresActiveAndArchivedProjectsWithoutInventingDecisions() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "snapshot.json")
    let l = setup()
    defer { l.pending?.cancel() }
    try await enable(l.m)
    l.m.meetings.append(entry)
    await l.m.processAutomations(at: now.addingTimeInterval(3))
    let run = try XCTUnwrap(l.m.automation.runs.first)
    XCTAssertEqual(run.state, .review)
    // Persisted schema before per-candidate snooze checks. Use the former
    // wire payload, not a round trip of the new Swift implementation.
    var active = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ProjectData(l.m))) as? [String: Any])
    var book = try XCTUnwrap(active["automation"] as? [String: Any])
    var rows = try XCTUnwrap(book["runs"] as? [[String: Any]])
    rows[0]["report"] = ["open": 5, "done": 1, "overdue": 2, "limited": true,
                         "missing": 1, "conflicts": 1, "choices": ["old-A", "old-B"]] as [String: Any]
    book["runs"] = rows
    active["automation"] = book
    var archived = active
    let other = UUID()
    archived["uid"] = other.uuidString
    rows[0]["project"] = other.uuidString
    rows[0]["id"] = UUID().uuidString
    book["runs"] = rows
    archived["automation"] = book
    let bytes = try JSONSerialization.data(withJSONObject: ["projects": [active], "active": 0, "archived": [archived]])
    try bytes.write(to: url)
    for _ in 0..<2 {
      let migrated = Library(location: url)
      defer { migrated.pending?.cancel() }
      XCTAssertFalse(migrated.blocked)
      XCTAssertEqual(migrated.m.uid, run.project)
      XCTAssertEqual(migrated.archived.first?.uid, other)
      for model in migrated.projects + migrated.archived {
        let restored = try XCTUnwrap(model.automation.runs.first)
        XCTAssertEqual(restored.state, .review)
        XCTAssertTrue(restored.receipts.isEmpty)
        XCTAssertEqual(restored.pending, ["old-A", "old-B"])
        XCTAssertEqual(restored.report?.missing, 1)
        XCTAssertEqual(restored.report?.conflicts, 1)
        XCTAssertEqual(restored.report?.limited, true)
        XCTAssertEqual(restored.report?.overdue, 2)
        XCTAssertEqual(model.work.map(\.id), [7])
      }
      XCTAssertTrue(migrated.persist())
    }
  }

  func testSilentChoicesStayOutOfAutomationBeforeAndDuringDelivery() async throws {
    for duringDelivery in [false, true] {
      let l = setup()
      defer { l.pending?.cancel() }
      let p = l.m
      l.inboxTime = now
      try await enable(p)
      let added = entry
      p.meetings.append(added)
      let scan = try await p.analyzeProject(at: now)
      p.insights = scan
      let offers = scan.rows.filter { $0.links.contains { $0.meetingID == added.id } }
      XCTAssertEqual(offers.count, 2)
      guard offers.count == 2 else { return }
      let no = InboxID.insight(project: p.uid, key: offers[0].id)
      let later = InboxID.insight(project: p.uid, key: offers[1].id)
      let decide = {
        l.decline(no)
        l.snooze(later, until: self.now.addingTimeInterval(600))
      }
      if !duringDelivery { decide() }
      await p.processAutomations(at: now) { _, step in
        if duringDelivery && step == .deliver { decide() }
      }
      XCTAssertTrue(l.inboxSettings.declined?.contains(no) == true)
      XCTAssertNotNil(l.inboxSettings.snoozed?[later])
      let run = try XCTUnwrap(p.automation.runs.first)
      XCTAssertEqual(run.state, .done)
      XCTAssertTrue(run.pending.isEmpty)
      XCTAssertEqual(run.report?.missing, 0)
      XCTAssertEqual(p.work.count, 1)
      l.inboxTime = now.addingTimeInterval(610)
      XCTAssertEqual(l.inboxEntries.filter { $0.id == later }.count, 1)
    }
  }

  func testSnoozingAfterDeliveryHidesTheSuggestionUntilItIsDueAgain() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let p = l.m
    l.inboxTime = now
    try await enable(p)
    p.meetings.append(entry)
    await p.processAutomations(at: now)
    let run = try XCTUnwrap(p.automation.runs.first)
    let rows = try await p.reviewRun(run.id)
    let first = try XCTUnwrap(rows.first)
    let id = InboxID.insight(project: p.uid, key: first.id)
    l.snooze(id, until: now.addingTimeInterval(600))
    let stillOpen = try await p.reviewRun(run.id)
    XCTAssertEqual(stillOpen, Array(rows.dropFirst()))
    l.inboxTime = now.addingTimeInterval(610)
    let due = try await p.reviewRun(run.id)
    XCTAssertEqual(due, rows)
  }

  func testPartialRecordingCatalogCanBeRetriedForTheSameMeeting() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let p = l.m
    try await enable(p)
    let added = entry
    p.meetings.append(added)
    let unavailable = now.addingTimeInterval(15)
    p.recordingSource = .init(availability: { _ in .scanned(latestUnavailable: unavailable) })
    await p.processAutomations(at: unavailable)
    let run = try XCTUnwrap(p.automation.runs.first)
    XCTAssertEqual(run.state, .stopped)
    XCTAssertEqual(run.reason, .sources)
    XCTAssertNil(run.report)
    XCTAssertTrue(run.pending.isEmpty)
    p.recordingSource = .init()
    try await p.runAutomationNow(.meeting, now: now.addingTimeInterval(60))
    let updated = try XCTUnwrap(p.automation.run(run.id))
    XCTAssertEqual(updated.state, .review)
    XCTAssertEqual(updated.pending.count, 2)
    XCTAssertEqual(p.automation.runs.count, 1)
    XCTAssertEqual(p.work.count, 1)
  }

  func testPreviewStalePauseResumeDuplicateDeliveryDisableAndProjectBoundary() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let p = l.m, other = l.projects[1]
    let preview = try await p.previewAutomation(.meeting, now: now)
    do { try await other.enableAutomation(preview, at: now); XCTFail() } catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    p.work[0].name += " v2"
    do { try await p.enableAutomation(preview, at: now); XCTFail() } catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    try await enable(p)
    await l.runDueAutomations(at: now)
    XCTAssertTrue(p.automation.runs.isEmpty)
    try p.setAutomation(.meeting, mode: .paused)
    let added = entry
    other.meetings.append(added)
    p.meetings.append(added)
    await l.runDueAutomations(at: now.addingTimeInterval(5))
    XCTAssertTrue(p.automation.runs.isEmpty, "Во время паузы встреча не должна запускать сценарий")
    try p.setAutomation(.meeting, mode: .active)
    for _ in 0..<3 { await l.runDueAutomations(at: now.addingTimeInterval(10)) }
    XCTAssertTrue(other.automation.runs.isEmpty)
    XCTAssertEqual(p.automation.runs.count, 1)
    let run = try XCTUnwrap(p.automation.runs.first)
    XCTAssertEqual(run.completed, [.inspect,.compare,.deliver])
    XCTAssertEqual(run.state, .review)
    XCTAssertEqual(run.report?.missing, 2)
    XCTAssertEqual(run.pending.count, 2)
    XCTAssertEqual(p.work.count, 1)
    XCTAssertTrue(run.receipts.isEmpty)
    try await p.runAutomationNow(.meeting)
    XCTAssertEqual(p.automation.runs.count, 1)
    let id = InboxID.automation(project: p.uid, run: run.id)
    XCTAssertEqual(l.inboxEntries.filter { $0.id == id }.count, 1)
    l.move(1)
    l.openEntry(id)
    XCTAssertTrue(l.m === p)
    XCTAssertEqual(p.selectedRun, run.id)
    XCTAssertEqual(p.preference, .automations)
    XCTAssertTrue(p.settings)
    try p.setAutomation(.meeting, mode: nil)
    XCTAssertEqual(p.automation.run(run.id)?.reason, .disabled)
    p.meetings.append(entry)
    await l.runDueAutomations()
    XCTAssertEqual(p.automation.runs.count, 1)
    XCTAssertEqual(p.work.count, 1)
  }

  func testPauseThenResumeWhileReviewingInvalidatesBothReviewAndApproval() async throws {
    let l = setup()
    let p = l.m
    try await enable(p)
    p.meetings.append(entry)
    await l.runDueAutomations(at: now.addingTimeInterval(5))
    let run = try XCTUnwrap(p.automation.runs.first)
    var lock = false
    p.recordingSource = .init(availability: { [weak p] _ in
      if !lock, let p {
        lock = true
        do {
          try p.setAutomation(.meeting, mode: .paused)
          try p.setAutomation(.meeting, mode: .active)
        } catch { XCTFail(error.localizedDescription) }
      }
      return .scanned(latestUnavailable: nil)
    })
    do { _ = try await p.reviewRun(run.id); XCTFail("Повторно включённый сценарий требует новой проверки") }
    catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    XCTAssertTrue(lock)
    let rows = try await p.reviewRun(run.id)
    let row = try XCTUnwrap(rows.first)
    lock = false
    do { _ = try await l.confirmInsight(row, runID: run.id); XCTFail("Устаревшее подтверждение создало задачу") }
    catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    XCTAssertTrue(lock)
    XCTAssertEqual(p.work.count, 1)
    XCTAssertEqual(p.automation.runs.first, run)
    p.recordingSource = .init()
    let fresh = try await p.reviewRun(run.id)
    try await l.confirmInsight(try XCTUnwrap(fresh.first), runID: run.id)
    XCTAssertEqual(p.work.count, 2)
  }

  func testMeetingResultIsNotCurrentTaskCountAndPreservesBothSearchScopes() async throws {
    let l = setup()
    let p = l.m, other = l.projects[1]
    try await enable(p)
    let meeting = entry
    p.meetings.append(meeting)
    await l.runDueAutomations(at: now.addingTimeInterval(5))
    let run = try XCTUnwrap(p.automation.runs.first)
    let id = InboxID.automation(project: p.uid, run: run.id)
    func entryRow() throws -> InboxEntry { try XCTUnwrap(l.inboxEntries.first { $0.id == id }) }
    let row = try entryRow()
    XCTAssertTrue(row.title.contains(meeting.name))
    XCTAssertFalse(row.text.contains("Открыто задач"))
    XCTAssertTrue(row.text.contains("2 поручения"))
    l.move(1)
    p.scope = "Только встреча"
    p.scopeMeeting = meeting.id
    other.scope = "Только задачи"
    other.threads[0].draft = "Черновик на прежнем месте"
    other.inbox = true
    l.openEntry(id)
    XCTAssertTrue(l.m === p)
    XCTAssertEqual(p.scope, "Только встреча")
    XCTAssertEqual(p.scopeMeeting, meeting.id)
    try p.setAutomation(.meeting, mode: .paused)
    p.recordingSource = .init(availability: { _ in
      XCTFail("Сценарий на паузе даже не должен запрашивать список источников")
      return .scanned(latestUnavailable: nil)
    })
    do { _ = try await p.reviewRun(run.id); XCTFail("Пауза не должна заново читать материалы") }
    catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    p.recordingSource = .init()
    try p.setAutomation(.meeting, mode: .active)
    let proposals = try await p.reviewRun(run.id)
    let source = try XCTUnwrap(proposals.first?.row.links.first)
    let quote = try XCTUnwrap(proposals.first)
    try await l.openInsightSource(source, for: quote.row, offer: quote)
    XCTAssertEqual(p.viewedMeeting, meeting.id)
    XCTAssertEqual(p.pane, .meeting)
    XCTAssertFalse(p.settings)
    XCTAssertEqual(p.runReturn?.run, run.id)
    p.back()
    XCTAssertTrue(p.settings)
    XCTAssertEqual(p.selectedRun, run.id)
    XCTAssertEqual(p.runOrigin, other.uid)
    XCTAssertNil(p.runReturn)
    p.closePreferences()
    XCTAssertTrue(l.m === other)
    XCTAssertTrue(other.inbox)
    XCTAssertEqual(l.inboxFocus, id)
    l.openEntry(id)
    let created = try await l.confirmInsight(try XCTUnwrap(proposals.first), runID: run.id)
    let card = try XCTUnwrap(p.work.first { $0.id == created })
    l.openRunTask(card, from: p, run: run.id)
    XCTAssertEqual(p.pane, .task)
    XCTAssertEqual(p.task.id, created)
    p.returnToRun()
    XCTAssertTrue(p.settings)
    XCTAssertEqual(p.selectedRun, run.id)
    XCTAssertEqual(try entryRow().text.contains("Создано задач — 1"), true)
    try p.finishReview(run.id)
    let completed = try entryRow()
    XCTAssertTrue(completed.text.contains("Создано задач — 1"))
    XCTAssertTrue(completed.text.contains("Пропущено — 1"))
    XCTAssertFalse(completed.text.contains("без задач"))
    XCTAssertFalse(completed.text.contains("Открыто задач"))
    l.returnFromInboxRun(p)
    XCTAssertTrue(l.m === other)
    XCTAssertTrue(other.inbox)
    XCTAssertFalse(p.settings)
    XCTAssertEqual(other.scope, "Только задачи")
    XCTAssertEqual(other.threads[0].draft, "Черновик на прежнем месте")
    XCTAssertEqual(l.inboxFocus, id)
    XCTAssertNil(p.selectedRun)
    XCTAssertNil(p.runOrigin)
    l.inboxSettings.archived.insert(id)
    l.openEntry(id)
    XCTAssertTrue(l.m === p)
    p.back()
    XCTAssertTrue(l.m === other)
    XCTAssertTrue(l.inboxSettings.archived.contains(id))
    XCTAssertEqual(l.inboxFocus, id)
  }

  func testFailedDeliveryRestartAndRetryRetainsProgressApprovalsAndNoUserTextInJournal() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "profile.json")
    let l = setup(url)
    defer { l.pending?.cancel() }
    let m = l.m
    try await enable(m)
    m.meetings.append(entry)
    var executed: [AutomationRun.Step] = []
    await m.processAutomations(at: now.addingTimeInterval(5)) { _, step in
      executed.append(step)
      if step == .deliver { throw NSError(domain: "Bearer synthetic-secret", code: 401) }
    }
    let failed = try XCTUnwrap(m.automation.runs.first)
    XCTAssertEqual(failed.completed, [.inspect, .compare])
    XCTAssertEqual(failed.state, .stopped)
    XCTAssertEqual(failed.reason, .sources)
    let reopened = Library(location: url)
    defer { reopened.pending?.cancel() }
    let p = reopened.m
    try p.retryRun(failed.id)
    await p.processAutomations(at: now.addingTimeInterval(10)) { _, step in executed.append(step) }
    XCTAssertEqual(executed, [.inspect, .compare, .deliver, .deliver])
    XCTAssertEqual(p.automation.run(failed.id)?.state, .review)
    let rows = try await p.reviewRun(failed.id)
    XCTAssertEqual(rows.count, 2)
    let first = try XCTUnwrap(rows.first)
    let task = try await reopened.confirmInsight(first, runID: failed.id)
    XCTAssertEqual(task, 8)
    do { _ = try await reopened.confirmInsight(first, runID: failed.id); XCTFail() } catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    let again = Library(location: url)
    defer { again.pending?.cancel() }
    let owner = again.m
    let left = try await owner.reviewRun(failed.id)
    XCTAssertEqual(left.count, 1)
    XCTAssertEqual(owner.automation.run(failed.id)?.receipts.first?.created, 8)
    XCTAssertEqual(owner.work.count, 2)
    try owner.cancelRun(failed.id)
    XCTAssertEqual(owner.automation.run(failed.id)?.state, .cancelled)
    XCTAssertThrowsError(try owner.retryRun(failed.id))
    do { _ = try await again.confirmInsight(try XCTUnwrap(left.first), runID: failed.id); XCTFail() }
    catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    let json = String(decoding: try JSONEncoder().encode(owner.automation), as: UTF8.self)
    for forbidden in ["СЕКРЕТ", "Секретный контур", "Лев", "Мария", "Подготовлю", "смету", "протокол", "Bearer", "synthetic-secret"] {
      XCTAssertFalse(json.contains(forbidden), forbidden)
    }
    XCTAssertEqual(owner.automation.run(failed.id)?.stops, [.sources, .cancelled])
  }

  func testCrashAfterDurableComparisonResumesOnlyDeliveryAndNeverWritesToConstance() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let m = l.m
    try await enable(m)
    m.meetings.append(entry)
    var saved: Data?
    await m.processAutomations { _, step in
      if step == .deliver { saved = try JSONEncoder().encode(ProjectData(m)) }
    }
    let copy = try JSONDecoder().decode(ProjectData.self, from: XCTUnwrap(saved)).restore()
    var observed: [AutomationRun.Step] = []
    for _ in 0..<2 { await copy.processAutomations { _, step in observed.append(step) } }
    XCTAssertEqual(observed, [.deliver])
    XCTAssertEqual(copy.automation.runs.count, 1)
    XCTAssertEqual(copy.automation.runs[0].state, .review)
    XCTAssertEqual(copy.work.count, 1)
    let api = TestBoard()
    copy.knowledge = api.knowledge
    try copy.connectBoard(api.config(copy), board: api.snapshot, key: "synthetic")
    try await copy.syncBoard(using: api)
    XCTAssertTrue(api.actions.isEmpty)
  }

  func testCancelDuringReadAndRevokeBeforeDeliveryCannotPublish() async throws {
    for revoke in [true, false] {
      let l = setup()
      defer { l.pending?.cancel() }
      let p = l.m
      try await enable(p)
      p.meetings.append(entry)
      await p.processAutomations { id, step in
        if revoke && step == .deliver { p.meetings.removeLast() }
        if !revoke && step == .compare { try p.cancelRun(id) }
      }
      let run = try XCTUnwrap(p.automation.runs.first)
      XCTAssertEqual(run.reason, revoke ? .access : .cancelled)
      XCTAssertFalse(run.delivered)
      XCTAssertEqual(p.work.count, 1)
      XCTAssertTrue(run.receipts.isEmpty)
      if revoke {
        try p.retryRun(run.id)
        await p.processAutomations()
        XCTAssertFalse(p.automation.run(run.id)?.delivered ?? true)
      }
    }
  }

  @MainActor private final class Gate {
    var permitted = true
    var duringNextRead: (@MainActor () async throws -> Void)?
    var service: WorkspaceKnowledge {
      let service = WorkspaceAgentService(authorize: { [self] id,_ in
        if let call = duringNextRead {
          duringNextRead = nil
          try await call()
        }
        return .init(revision: "same", owners: permitted ? [.init(id: id, name: "Локально", policy: .denied)] : [])
      }, route: { .init(model: "test") }, key: { _ in XCTFail("No generation"); return "" })
      return .init(read: { _,_ in [] }, lookup: { _,_ in .init(entries: []) },
                   extract: { _ in [] }, agent: service, enqueue: { _,_ in XCTFail() })
    }
  }

  func testRevokingAccessBetweenDisplayingAndClickingACitationHidesItsText() async throws {
    let l = setup(), p = l.m, gate = Gate()
    p.knowledge = gate.service
    p.linked = true
    try await enable(p)
    p.meetings.append(entry)
    await p.processAutomations(at: now.addingTimeInterval(5))
    let run = try XCTUnwrap(p.automation.runs.first)
    l.openEntry(.automation(project: p.uid, run: run.id))
    let rows = try await p.reviewRun(run.id)
    let offer = try XCTUnwrap(rows.first)
    let link = try XCTUnwrap(offer.row.links.first)
    XCTAssertTrue(p.canReview(offer))
    gate.permitted = false
    do { try await l.openInsightSource(link, for: offer.row, offer: offer); XCTFail("Открылась отозванная цитата") }
    catch { XCTAssertEqual(error as? InsightProblem, .denied) }
    XCTAssertTrue(p.settings)
    XCTAssertNil(p.viewedMeeting)
    XCTAssertNil(p.runReturn)
    XCTAssertFalse(p.canReview(offer))
    XCTAssertNil(p.insights)
    p.closePreferences()
    XCTAssertTrue(p.inbox)
    gate.permitted = true
    await p.refreshInsights(force: true)
    let id = InboxID.insight(project: p.uid, key: offer.id)
    gate.permitted = false
    do { try await l.openInsightSource(link, for: offer.row); XCTFail("Открылась отозванная цитата из входящих") }
    catch { XCTAssertEqual(error as? InsightProblem, .denied) }
    XCTAssertFalse(l.inboxSettings.read.contains(id))
    XCTAssertTrue(p.inbox)
    XCTAssertNil(p.viewedMeeting)
    gate.permitted = true
    await p.refreshInsights(force: true)
    try await l.openInsightSource(link, for: offer.row)
    XCTAssertEqual(p.viewedMeeting, link.meetingID)
    XCTAssertTrue(l.inboxSettings.read.contains(id))
    XCTAssertFalse(p.inbox)
  }

  func testLostOwnerAfterCheckpointAndAtConfirmationCannotWriteOrPublish() async throws {
    for phase in ["delivery", "commit"] {
      let l = setup()
      defer { l.pending?.cancel() }
      let m = l.m, gate = Gate()
      m.knowledge = gate.service
      m.linked = true
      try await enable(m)
      m.meetings.append(entry)
      await m.processAutomations { _, step in
        if phase == "delivery" && step == .deliver { throw InsightProblem.unreadable }
      }
      let run = try XCTUnwrap(m.automation.runs.first)
      if phase == "delivery" {
        m.automation = try JSONDecoder().decode(AutomationBook.self, from: JSONEncoder().encode(m.automation))
        gate.permitted = false
        try m.retryRun(run.id)
        await m.processAutomations()
        XCTAssertEqual(m.automation.run(run.id)?.reason, .access)
        XCTAssertEqual(m.automation.run(run.id)?.delivered, false)
        XCTAssertNil(m.insights)
      } else {
        let rows = try await m.reviewRun(run.id)
        let row = try XCTUnwrap(rows.first)
        gate.permitted = false
        do { _ = try await l.confirmInsight(row, runID: run.id); XCTFail("Отозван доступ") }
        catch { XCTAssertEqual(error as? InsightProblem, .denied) }
      }
      XCTAssertEqual(m.work.count, 1)
      XCTAssertEqual(m.automation.run(run.id)?.receipts.count, 0)
    }
  }

  func testDurableComparisonCannotPublishAfterEditAndCanBeRefreshedOnce() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let m = l.m
    try await enable(m)
    m.meetings.append(entry)
    await m.processAutomations { _, step in
      if step == .deliver { throw InsightProblem.storage }
    }
    let run = try XCTUnwrap(m.automation.runs.first)
    XCTAssertEqual(run.report?.missing, 2)
    m.meetings[1].text = "02:10 Лев — Вопрос решён."
    try m.retryRun(run.id)
    await m.processAutomations()
    XCTAssertEqual(m.automation.run(run.id)?.delivered, false, "Результат устаревшего шага опубликован")
    XCTAssertEqual(m.automation.run(run.id)?.reason, .changed)
    try await m.runAutomationNow(.meeting)
    XCTAssertEqual(m.automation.runs.count, 1)
    XCTAssertEqual(m.automation.run(run.id)?.completed, [.inspect, .compare, .deliver])
    XCTAssertEqual(m.automation.run(run.id)?.report?.missing, 0)
    XCTAssertEqual(m.automation.run(run.id)?.state, .done)
  }

  func testDisableInvalidatesSuspendedEnableAndStalePreview() async throws {
    let l = setup()
    let p = l.m, gate = Gate(), stamp = now
    p.knowledge = gate.service
    p.linked = true
    let preview = try await p.previewAutomation(.meeting, now: stamp)
    var toggled = false
    gate.duringNextRead = {
      try await p.enableAutomation(preview, at: stamp)
      XCTAssertEqual(p.automation.rule(.meeting)?.mode, .active)
      try p.setAutomation(.meeting, mode: nil)
      toggled = true
    }
    for _ in 1...2 {
      do { try await p.enableAutomation(preview, at: stamp); XCTFail("Старое согласие повторно включило правило") }
      catch { XCTAssertEqual(error as? InsightProblem, .stale) }
      XCTAssertTrue(toggled)
      XCTAssertTrue(p.automation.rules.isEmpty)
    }
    p.meetings.append(entry)
    await p.processAutomations()
    XCTAssertTrue(p.automation.runs.isEmpty)
    if p.automation.rules.isEmpty {
      let newPreview = try await p.previewAutomation(.meeting)
      try await p.enableAutomation(newPreview)
      XCTAssertEqual(p.automation.rule(.meeting)?.mode, .active)
    }
  }

  func testReplacedSnapshotRemovesOldEvidenceFromTheOpenReport() async throws {
    let l = setup(), p = l.m
    try await enable(p)
    let source = entry
    p.meetings.append(source)
    await p.processAutomations(at: now.addingTimeInterval(5))
    let run = try XCTUnwrap(p.automation.runs.first)
    let rows = try await p.reviewRun(run.id)
    XCTAssertEqual(rows.count, 2)
    XCTAssertTrue(rows.allSatisfy { p.canReview($0) })
    p.meetings.removeLast()
    await p.refreshInsights(force: true)
    XCTAssertTrue(try XCTUnwrap(p.insights).matches(p))
    XCTAssertFalse(rows.contains { p.canReview($0) })
    do { _ = try await p.reviewRun(run.id); XCTFail("Удалённая встреча осталась доступна") }
    catch { XCTAssertEqual(error as? InsightProblem, .missingMeeting) }
    p.meetings.append(source)
    let restored = try await p.reviewRun(run.id)
    XCTAssertEqual(restored.count, 2)
    p.meetings[p.meetings.count - 1].text = "01:15 Лев — Подготовлю смету.\n01:32 Мария — Подготовлю план."
    await p.refreshInsights(force: true)
    XCTAssertEqual(try XCTUnwrap(p.insights).rows.count, 3)
    XCTAssertFalse(restored.contains { $0.title.contains("протокол") && p.canReview($0) })
    XCTAssertEqual(p.automation.runs.first, run)
    XCTAssertEqual(p.work.count, 1)
  }

  func testResumeRequiresANewOfferEvenWhenTheEvidenceIsIdentical() async throws {
    let l = setup(), p = l.m
    try await enable(p)
    p.meetings.append(entry)
    await p.processAutomations(at: now.addingTimeInterval(5))
    let run = try XCTUnwrap(p.automation.runs.first)
    let rows = try await p.reviewRun(run.id)
    let old = try XCTUnwrap(rows.first)
    try p.setAutomation(.meeting, mode: .paused)
    try p.setAutomation(.meeting, mode: .active)
    let next = try await p.reviewRun(run.id)
    let fresh = try XCTUnwrap(next.first)
    XCTAssertEqual(old.id, fresh.id)
    do { _ = try await l.confirmInsight(old, runID: run.id); XCTFail("Старое подтверждение прошло после паузы") }
    catch { XCTAssertEqual(error as? InsightProblem, .stale) }
    XCTAssertEqual(p.work.count, 1)
    XCTAssertEqual(p.automation.runs.first, run)
    try await l.confirmInsight(fresh, runID: run.id)
    XCTAssertEqual(p.work.count, 2)
  }

  func testConcurrentEnableCannotSurviveDisable() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let m = l.m
    let preview = try await m.previewAutomation(.meeting, now: now)
    // Both callers begin against a missing rule before the detached comparison returns.
    let calls = (0...1).map { _ in Task { @MainActor in
      do { try await m.enableAutomation(preview, at: now); return true }
      catch { XCTAssertEqual(error as? InsightProblem, .stale); return false }
    }}
    var accepted = 0
    for call in calls where await call.value { accepted += 1 }
    XCTAssertEqual(accepted, 1)
    XCTAssertEqual(m.automation.rules.count, 1)
    try m.setAutomation(.meeting, mode: nil)
    m.meetings.append(entry)
    await m.processAutomations()
    XCTAssertTrue(m.automation.rules.isEmpty)
    XCTAssertTrue(m.automation.runs.isEmpty)
  }

  func testThirteenMeetingsAfterPauseDoNotStarveOldestOrInventCancelledWork() async throws {
    let l = setup()
    defer { l.pending?.cancel() }
    let m = l.m
    try await enable(m)
    try m.setAutomation(.meeting, mode: .paused)
    m.meetings.append(entry)
    for i in 2...13 {
      let text = i == 2 ? "Лев — Задачу подготовить смету отменили." : "Обсудили статус проекта."
      m.meetings.append(.init(name: "Статус", text: text, date: now.addingTimeInterval(Double(i))))
    }
    try m.setAutomation(.meeting, mode: .active)
    for _ in 0..<3 { await m.processAutomations(at: now.addingTimeInterval(20)) }
    XCTAssertEqual(m.automation.runs.count, 13)
    XCTAssertEqual(Set(m.automation.runs.map(\.event)).count, 13)
    XCTAssertTrue(m.automation.runs.allSatisfy { $0.delivered && $0.reason == nil })
    let first = try XCTUnwrap(m.automation.runs.first { $0.meeting == Attachment(m.meetings[1]).meetingToken })
    XCTAssertEqual(first.report?.limited, true)
    if first.state == .review {
      let rows = try await m.reviewRun(first.id)
      XCTAssertFalse(rows.contains { $0.title.contains("смету") })
    }
  }

  func testLocalCivilTimeSleepRestartAndRepeatedHourAreOneReviewPerDay() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
    let start = try XCTUnwrap(calendar.date(from: .init(year: 2027, month: 11, day: 7, hour: 0, minute: 30)))
    let l = setup()
    defer { l.pending?.cancel() }
    let m = l.m
    let preview = try await m.previewAutomation(.daily, hour: 1, now: start)
    try await m.enableAutomation(preview, at: start)
    await m.processAutomations(at: start, calendar: calendar)
    XCTAssertTrue(m.automation.runs.isEmpty)
    for offset: TimeInterval in [1800, 5400, 7200, 55_000] {
      await m.processAutomations(at: start.addingTimeInterval(offset), calendar: calendar)
    }
    XCTAssertEqual(m.automation.runs.count, 1)
    let next = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: start.addingTimeInterval(55_000)))
    await m.processAutomations(at: next, calendar: calendar)
    XCTAssertEqual(m.automation.runs.count, 2)
    XCTAssertEqual(m.automation.runs.first?.report?.done, 1)
    XCTAssertEqual(m.automation.runs.first?.report?.open, 0)
  }
}
