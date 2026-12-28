import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class AgentFlowTests: XCTestCase {
  func testThreeMeetingsEditCancelPersistAndRepeat() async throws {
    for cloud in [false, true] {
      let f = AgentFixture()
      f.stepJSON = AgentFixture.comparisonPlan
      let before = f.m.work
      try await f.send(AgentFixture.compare, cloud: cloud)
      let m = f.message
      XCTAssertNil(m.status, m.answer)
      XCTAssertEqual(m.agentTools, [.listMeetings,.readTranscript,.listTasks,.compareTasks], m.answer)
      XCTAssertEqual(f.calls, cloud ? 1 : 0)
      for phrase in ["Выполнено", "Проверить данные", "Отменено", "Обновить баннер", "Нужно уточнить",
                     "Отправить смету", "Уже в задачах", "Согласовать релиз", "Нет задачи", "Подготовить макет"] {
        XCTAssertTrue(m.answer.contains(phrase), "\(phrase) / \(m.answer)")
      }
      XCTAssertFalse(m.answer.contains("архив"))
      XCTAssertEqual(Set(m.citations.compactMap(\.stamp)), ["02:31","03:09","04:02","05:10","07:40","08:00"])
      XCTAssertEqual(Set(m.citations.compactMap(\.taskID)), [1,2])
      XCTAssertEqual(f.m.work, before)
      let cancelled = try XCTUnwrap(f.review)
      XCTAssertEqual(cancelled.edits.map(\.draft.title), ["Подготовить макет"])
      cancelled.cancel(in: f.m)
      await cancelled.apply(to: f.m)
      XCTAssertEqual(f.m.work, before)
      XCTAssertNil(f.review)
      try await f.send(AgentFixture.compare, cloud: cloud)
      let active = try XCTUnwrap(f.review)
      let first = try XCTUnwrap(active.edits.first)
      XCTAssertEqual(first.draft.assignee, "Алексей")
      XCTAssertNotEqual(first.draft.due, TaskDeadline.none)
      active.edits[0].draft.title = "Согласовать релиз"
      XCTAssertFalse(active.canApply)
      active.edits[0].draft.title = "Подготовить макет лендинга"
      f.m.assign("Маша", to: .agent(active.id, first.id))
      f.m.setDue("Без срока", for: .agent(active.id, first.id))
      XCTAssertTrue(active.canApply)
      await active.apply(to: f.m)
      await active.apply(to: f.m)
      XCTAssertEqual(f.m.work.count, 3, active.failed ?? "")
      let task = try XCTUnwrap(f.m.work.last)
      XCTAssertEqual(task.name, "Подготовить макет лендинга")
      XCTAssertEqual(task.links?.first?.stamp, "04:02")
      XCTAssertEqual(task.who, "Маша")
      XCTAssertEqual(task.due, TaskDeadline.none)
      XCTAssertEqual(f.message.agentSavedTasks, [3])
      let data = try JSONEncoder().encode(ProjectData(f.m))
      let restored = try JSONDecoder().decode(ProjectData.self, from: data).restore()
      XCTAssertEqual(restored.work, f.m.work)
      XCTAssertEqual(restored.threads[0].messages.last?.agentSavedTasks, [3])
      restored.threads[0].draft = AgentFixture.compare
      restored.send(using: .local)
      if let id = restored.responding { await restored.answerTasks[id]?.value }
      XCTAssertTrue(restored.agentReviews.isEmpty)
      XCTAssertTrue(restored.threads[0].messages.last?.answer.contains("T-3") == true)
      XCTAssertEqual(restored.work.count, 3)
    }
  }

  func testLinkedTasksAreNotExpandedToAllTasksByAPlanner() async throws {
    let f = AgentFixture()
    let question = "Какие открытые задачи связаны с последней встречей?"
    let newest = Attachment(f.m.meetings[3])
    f.m.work[0].links = [newest] // closed
    f.m.work[1].links = [Attachment(f.m.meetings[2])] // open, older meeting
    f.stepJSON = #"{"plan":"list_meetings.1+list_tasks.open"}"#
    try await f.send(question)
    XCTAssertEqual(f.message.citations.map(\.identity), [newest.identity])
    XCTAssertFalse(f.message.answer.contains("T-"))
    f.m.work[1].links = [newest]
    try await f.send(question)
    XCTAssertEqual(f.message.citations.compactMap(\.taskID), [2])
    f.stepJSON = #"{"plan":"list_tasks.open"}"#
    try await f.send(question)
    XCTAssertEqual(f.message.status, .failed)
    XCTAssertTrue(f.message.citations.isEmpty)
    let calls = f.calls
    try await f.send(question, selected: [newest])
    XCTAssertEqual(f.message.status, .failed)
    XCTAssertEqual(f.calls, calls)
  }

  func testUpdatedPermissionsEditedCardsAndSelectionInvalidateReview() async throws {
    for cause in 0...3 {
      let f = AgentFixture()
      f.stepJSON = #"{"plan":"list_tasks.all+update_task"}"#
      try await f.send("Закрой задачу T-2")
      let draft = try XCTUnwrap(f.review, f.message.answer)
      XCTAssertEqual(draft.selected.first?.stage, .done)
      XCTAssertEqual(f.m.work[1].stage, .doing)
      switch cause {
      case 0: f.revision = "r2"
      case 1: f.m.work[1].name = "Другая задача"
      case 2: f.route = .init(endpoint: try ModelEndpoint("https://example.test"), model: f.route.model)
      default: f.policy = .denied
      }
      await draft.apply(to: f.m)
      XCTAssertNotNil(draft.failed)
      XCTAssertEqual(f.m.work[1].stage, .doing)
    }
    let f = AgentFixture()
    try await f.send("Закрой задачу T-2", cloud: false)
    let draft = try XCTUnwrap(f.review, f.message.answer)
    await draft.apply(to: f.m)
    XCTAssertEqual(f.m.work[1].stage, .done)
    XCTAssertEqual(f.message.agentSavedTasks, [2])
  }

  func testSelectedDocumentIsolationPreviewAndStaleVersion() async throws {
    let f = AgentFixture()
    let doc = Attachment(f.doc)
    f.stepJSON = #"{"plan":"read_document"}"#
    f.secondOwner = true
    try await f.send("Прочитай документ", selected: [doc])
    XCTAssertTrue(f.m.previews[f.message.id]?.blocked == true)
    XCTAssertEqual(f.calls, 0)
    f.m.stopReply(f.message.id)
    f.secondOwner = false
    try await f.send("Прочитай документ", selected: [doc], approve: false)
    let card = try XCTUnwrap(f.m.previews[f.message.id])
    f.m.availableDocuments = [f.neighbour]
    f.m.confirmGeneration(f.message.id, previewID: card.id, approved: card.required)
    await f.m.answerTasks[f.message.id]?.value
    XCTAssertEqual(f.message.status, .failed)
    XCTAssertEqual(f.calls, 0)
    f.m.availableDocuments = [f.doc]
    try await f.send("Какой лимит заявок?", selected: [doc])
    XCTAssertEqual(f.message.citations.first?.document, f.doc, f.message.answer)
    XCTAssertTrue(f.message.answer.contains("12"))
    XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
    XCTAssertEqual(f.latestInput?.allowed, [.readDocument, .searchSources])
    XCTAssertTrue(f.m.agentReviews.isEmpty)
    f.stepJSON = #"{"plan":"search_sources"}"#
    try await f.send("Найди лимит заявок")
    XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
    XCTAssertEqual(f.message.citations.first?.document?.version, f.doc.version, f.message.answer)
    f.m.availableDocuments = []
    XCTAssertFalse(f.m.canCite(f.message.citations))
  }

  func testMemorySourceApprovalAndRevalidation() async throws {
    let f = AgentFixture()
    f.stepJSON = #"{"plan":"search_memory"}"#
    try await f.send("Какой лимит в памяти?")
    XCTAssertTrue(f.message.answer.contains("12"), f.message.answer)
    XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
    XCTAssertEqual(f.message.citations.first?.segmentKey, "p2")
    for stale in [true,false,false] {
      try await f.send("Запомни лимит заявок", selected: [Attachment(f.doc)], cloud: false)
      let review = try XCTUnwrap(f.review, f.message.answer)
      f.m.beginNote(review.memoryLinks, review: review)
      let note = try XCTUnwrap(f.m.memoryNote)
      await note.load(in: f.m)
      if stale { f.revision = "r2" }
      note.text = "Лимит заявок равен 12 в сутки."
      await note.save(in: f.m)
      await note.save(in: f.m)
      let values = await f.notes.values
      XCTAssertEqual(values.count, stale ? 0 : 1)
      if stale { XCTAssertNotNil(note.error); review.cancel(in: f.m) }
      else { XCTAssertNotNil(note.result); XCTAssertNil(f.review) }
      f.m.dismissModal()
    }
  }

  func testMissingNoteAndAmbiguousAssignments() async throws {
    let f = AgentFixture()
    try await f.send("Запомни номер рейса 99276", selected: [Attachment(f.doc)], cloud: false)
    XCTAssertNil(f.review)
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertFalse(f.message.answer.contains("12"))

    try await f.send("Назначь задачу Т-2 на Олега", cloud: false)
    let review = try XCTUnwrap(f.review)
    XCTAssertEqual(review.edits.first?.draft.assignee, "Олега")
    XCTAssertEqual(f.m.work.last?.who, "Юля")
    review.cancel(in: f.m)
    let minutes = Minutes(name: "Сверка", text: """
    01:40 Участники — Проверю вариант.
    02:31 Катя — Подготовить отчёт не отменили.
    03:12 Егор — Не проверили таблицу.
    """, date: .now)
    let rows = AgentLine.manual(minutes).compactMap(MeetingCommitment.extract)
    XCTAssertEqual(rows.map(\.outcome), [.proposed, .ambiguous, .ambiguous])
    XCTAssertEqual(rows.first?.actor, "Без исполнителя")
  }

  func testTimeoutCancellationAndProjectChangeStopProgress() async throws {
    for mode in 0...3 {
      let f = AgentFixture()
      let run = try await f.run("Покажи задачи", deadline: mode == 0 ? .milliseconds(30) : .seconds(1),
                                lifetime: mode == 3 ? .zero : .seconds(60))
      f.planner = { _, validate, _ in
        if mode == 0 { try await Task.sleep(for: .seconds(20)) }
        if mode == 1 { run.cancel() }
        if mode == 2 { f.m.uid = UUID() }
        try await validate()
        return .init(content: f.stepJSON)
      }
      do {
        _ = try await run.runCloud(approved: [f.m.uid])
        XCTFail("Получен ответ после отмены или отзыва доступа")
      } catch {
        if mode == 1 { XCTAssertTrue(error is CancellationError) }
        else { XCTAssertEqual(error as? AgentFailure, [0: .timeout, 2: .stale, 3: .expired][mode]) }
      }
      XCTAssertTrue(run.tasks.isEmpty)
      XCTAssertTrue(f.m.agentReviews.isEmpty)
      XCTAssertTrue(run.started.duration(to: .now) < .seconds(2))
      f.planner = nil
    }
  }
}
