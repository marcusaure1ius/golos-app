import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class AgentFlowTests: XCTestCase {
  func testMarkDoneRequiresUnambiguousPositiveRequestAndApproval() async throws {
    for request in ["Отметь задачу T-2 как выполненную.", "Пометь Т‑2 завершённой", "Пожалуйста, отметь T-2 как готовую"] {
      let f = AgentFixture()
      let before = f.m.work
      f.stepJSON = #"{"plan":"list_tasks.all+update_task"}"#
      try await f.send(request)
      XCTAssertEqual(f.m.work, before)
      XCTAssertEqual(f.review?.edits.first?.stage, .done, "Для явного завершения задачи не создан черновик")
      XCTAssertEqual(f.review?.edits.first?.before?.code, "T-2")
    }
    for request in ["Не отмечай задачу T-2 выполненной", "Отметь T-2 не выполненной", "Отметь T-2 и T-3 выполненными",
                    "Что значит «отметь T-2 как выполненную»?", "Отметь задачу T-2 как выполненную, если всё готово",
                    "Отметь в тексте, что задача T-2 выполнена", "Отметь T-2 выполненной?"] {
      XCTAssertFalse(AgentScope.requestsUpdate(LocalQuestion(request)), request)
    }
    // Explicit identifiers remain restrictive even if they don't fit
    // in a machine integer. The attachment is not a fallback target.
    for code in ["T-1", "T-99999999999999999999999", "Т‑99999999999999999999999"] {
      let f = AgentFixture()
      let before = f.m.work
      f.stepJSON = #"{"plan":"list_tasks.all+update_task"}"#
      try await f.send("Отметь задачу \(code) как выполненную.", selected: [Attachment(f.m.work[1])])
      XCTAssertEqual(f.m.work, before)
      XCTAssertNil(f.review, "Посторонний номер задачи не должен выбирать вложенную карточку")
    }
  }

  func testReviewRequiresTheSameRecentMeetingWindow() async throws {
    for change in ["cancelled", "unavailable", "loading", "older", "tie"] {
      let f = AgentFixture()
      try await f.send(AgentFixture.compare, cloud: false)
      let review = try XCTUnwrap(f.review)
      XCTAssertEqual(review.edits.map { $0.draft.title }, ["Подготовить макет"])
      let before = f.m.work
      switch change {
      case "loading": f.m.recordingSource = WorkspaceRecordings(availability: { _ in .loading })
      case "unavailable": f.m.recordingSource = WorkspaceRecordings(availability: { _ in .scanned(latestUnavailable: .distantFuture) })
      default:
        let date = change == "older" ? Date.distantPast : change == "tie" ? f.m.meetings[1].date : .distantFuture
        f.m.meetings.append(Minutes(name: "Совещание", text: "Задачу подготовить макет отменили.", date: date))
      }
      await review.apply(to: f.m)
      if change == "older" {
        XCTAssertNil(review.failed)
        XCTAssertEqual(f.m.work.count, before.count + 1)
        XCTAssertEqual(f.m.work.last?.name, "Подготовить макет")
      } else {
        XCTAssertEqual(f.m.work, before, "Изменился набор последних встреч, задачи должны остаться прежними" + " · " + change)
        XCTAssertTrue(f.message.agentReviewPending == true, change)
        XCTAssertNotNil(review.failed, change)
      }
    }
  }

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

  func testWorkspaceConflictRollsBackAllProposedChanges() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "Workspace.json")
    let f = AgentFixture()
    let owner = Library(location: url, knowledge: f.m.knowledge)
    owner.projects = [f.m]
    owner.wire(f.m)
    defer { owner.pending?.cancel() }
    try await f.send(AgentFixture.compare, cloud: false)
    let review = try XCTUnwrap(f.review)
    let before = f.m.work
    let high = f.m.high
    XCTAssertTrue(owner.persist())
    let other = Library(location: url)
    other.m.threads[0].draft = "Текст во втором окне"
    XCTAssertTrue(other.persist())
    await review.apply(to: f.m)
    XCTAssertEqual(review.failed, AgentFailure.save.errorDescription)
    XCTAssertEqual(f.m.work, before)
    XCTAssertEqual(f.m.high, high)
    XCTAssertNil(f.message.agentSavedTasks)
    XCTAssertTrue(f.message.agentReviewPending == true)
    let restored = Library(location: url)
    XCTAssertEqual(restored.m.work, before)
    XCTAssertEqual(restored.m.threads[0].draft, "Текст во втором окне")
  }

  func testRecentMeetingTaskListsCannotProposeNewWork() async throws {
    let f = AgentFixture()
    let meetings = f.m.meetings.map(Attachment.init)
    f.m.work[0].links = [meetings[3]]  // finished
    f.m.work[1].links = [meetings[2]]  // open, second most recent
    f.m.work.append(Work(id: 3, name: "Старая задача", stage: .planned, prefix: "T"))
    f.m.work[2].links = [meetings[1]]
    let two = "Какие задачи с последних двух встреч ещё не завершены?"
    let three = "Покажи открытые задачи по трём последним встречам"
    for (question, count, ids) in [(two, 2, [2]), (three, 3, [2, 3])] {
      let code = "list_meetings.\(count)+list_tasks.open"
      let request = AgentPlanInput(question: question, model: "test", allowed: [
        .listMeetings, .listTasks, .readTranscript, .compareTasks, .projectContext
      ], attached: false)
      XCTAssertEqual(request.options.map(\.code), [code], "Вопрос о статусе запустил создание поручений")
      f.stepJSON = #"{"plan":"\#(code)"}"#
      try await f.send(question)
      XCTAssertNil(f.review)
      XCTAssertEqual(f.message.citations.compactMap(\.taskID), ids, "Нарушены границы выбранных встреч")
      let turn = Turn(id: UUID(), query: LocalQuestion(question), files: [], targets: [], scope: "Весь проект")
      let local = try XCTUnwrap(f.m.localAgentAnswer(turn))
      XCTAssertEqual(local.sources.compactMap(\.taskID), ids)
      XCTAssertEqual(local.sources.filter { $0.kind == .meeting }.count, count)
    }
    f.stepJSON = #"{"plan":"list_meetings.2+read_transcript+list_tasks.all+compare_tasks"}"#
    try await f.send(two)
    XCTAssertEqual(f.message.status, .failed)
    XCTAssertNil(f.review)
    f.m.meetings[1].date = f.m.meetings[2].date
    let turn = Turn(id: UUID(), query: LocalQuestion(two), files: [], targets: [], scope: "Весь проект")
    let ambiguous = try XCTUnwrap(f.m.localAgentAnswer(turn))
    XCTAssertTrue(ambiguous.sources.isEmpty)
    XCTAssertTrue(ambiguous.text.contains("Несколько встреч"))
  }

  func testAssigneeAndTaskIdentifierCannotTurnIntoOtherTools() async throws {
    let f = AgentFixture()
    let question = "Какие задачи с последних двух встреч поручены мне?"
    f.m.work[0].links = [Attachment(f.m.meetings[3])]
    f.m.work[1].links = [Attachment(f.m.meetings[2]), Attachment(f.m.meetings[3])]
    f.m.work[1].who = "Я"
    f.m.work.append(Work(id: 3, name: "Задача без связи", stage: .planned, who: "Я", prefix: "T"))
    let before = f.m.work
    f.stepJSON = #"{"plan":"list_meetings.2+list_tasks.all"}"#
    try await f.send(question)
    XCTAssertEqual(f.message.citations.compactMap(\.taskID), [2], "Список моих задач потерял исполнителя")
    XCTAssertEqual(f.message.agentTools, [.listMeetings, .listTasks])
    let turn = Turn(id: UUID(), query: LocalQuestion(question), files: [], targets: [], scope: "Весь проект")
    XCTAssertEqual(f.m.localAgentAnswer(turn)?.sources.compactMap(\.taskID), [2])
    f.m.work[1].who = "Юля"
    let empty = try XCTUnwrap(f.m.localAgentAnswer(turn))
    XCTAssertTrue(empty.text.contains("тебе") || empty.text.contains("твоих"), "Пустой ответ потерял фильтр исполнителя")
    XCTAssertTrue(empty.sources.compactMap(\.taskID).isEmpty)
    f.m.work[1].who = "Я"
    XCTAssertNil(f.review)
    f.stepJSON = #"{"plan":"list_meetings.2+read_transcript+list_tasks.all+compare_tasks"}"#
    try await f.send(question)
    XCTAssertEqual(f.message.status, .failed, "Запрос своих задач позволил запустить сверку")
    XCTAssertNil(f.review)
    XCTAssertEqual(f.m.work, before)

    let tools: Set<AgentTool> = [.listMeetings, .listTasks, .readTranscript, .searchMemory, .searchSources]
    let card = AgentPlanInput(question: "Что у нас по задаче T-404?", model: "test", allowed: tools, attached: false)
    XCTAssertEqual(card.options.map(\.code), ["list_tasks.all"], "Поиск номера карточки разрешил запрос к постороннему источнику")
    let quote = AgentPlanInput(question: "Где сказано «T-404»?", model: "test", allowed: tools, attached: false)
    XCTAssertNoThrow(try quote.decode(#"{"plan":"search_sources"}"#))
    for text in ["Найди упоминания T-404 в материалах проекта", "Где в материалах упоминается задача T-404?",
                 "Поищи в источниках упоминание карточки T-404"] {
      let mentions = AgentPlanInput(question: text, model: "test", allowed: tools, attached: false)
      XCTAssertEqual(mentions.options.map(\.code), ["search_sources"], "Вместо упоминаний в материалах предложено открыть задачу")
      XCTAssertThrowsError(try mentions.decode(#"{"plan":"list_tasks.all"}"#))
    }
    f.m.docs = [
      LocalDoc(url: URL(fileURLWithPath: "/test/Сверка.txt"), text: "Проверку передали в T-404.", status: "В индексе"),
      LocalDoc(url: URL(fileURLWithPath: "/test/Соседняя.txt"), text: "Проверку перенесли в T-4041.", status: "В индексе"),
      // A numeric filter rejects 4041 but still matches unrelated tickets and HTTP errors.
      LocalDoc(url: URL(fileURLWithPath: "/test/Другой код.txt"), text: "В материалах проекта есть упоминания ML-404.", status: "В индексе"),
      LocalDoc(url: URL(fileURLWithPath: "/test/Журнал.txt"), text: "В материалах проекта нашли упоминания ошибки 404.", status: "В индексе")
    ]
    f.stepJSON = #"{"plan":"search_sources"}"#
    try await f.send("Найди упоминания T-404 в материалах проекта")
    XCTAssertTrue(f.message.answer.contains("Проверку передали"), "Поиск упоминаний потерял точный номер")
    XCTAssertFalse(f.message.answer.contains("T-4041"))
    XCTAssertFalse(f.message.answer.contains("ML-404"))
    XCTAssertFalse(f.message.answer.contains("ошибки 404"))
    XCTAssertEqual(f.message.citations.map(\.identity), [Attachment(f.m.docs[0]).identity],
                   "Поиск упоминаний потерял точный номер")
    f.m.docs.removeFirst()
    try await f.send("Где в материалах упоминается задача T-404?")
    XCTAssertNil(f.message.status)
    XCTAssertEqual(f.message.agentTools, [.searchSources])
    XCTAssertTrue(f.message.citations.isEmpty, "Поиск упоминаний потерял точный номер")
    XCTAssertNil(f.review)
    XCTAssertEqual(f.m.work, before)
    XCTAssertNil(LocalQuestion("Найди упоминания T-404 в материалах проекта за февраль").taskMention)
    let meeting = AgentPlanInput(question: "Что обсуждали по T-404 на последней встрече?", model: "test",
                                 allowed: tools, attached: false)
    XCTAssertNoThrow(try meeting.decode(#"{"plan":"list_meetings.1+read_transcript"}"#))
    XCTAssertThrowsError(try meeting.decode(#"{"plan":"list_tasks.all"}"#))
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
      XCTAssertEqual(f.m.work[1].stage, .doing, "Нельзя менять статус карточки, отредактированной после просмотра")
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
      if !stale { XCTAssertFalse(f.message.answer.contains(AgentReview.noteHint)) }
      f.m.dismissModal()
    }
  }

  func testMemoryFromChangingFolderExplainsHowToPinWithoutSilentlySaving() async throws {
    let f = AgentFixture()
    let file = LocalDoc(url: URL(fileURLWithPath: "/test/watch/Регламент.txt"),
                        text: "Лимит заявок равен 17.", status: "В индексе", managed: true)
    f.m.docs = [file]
    try await f.send("Запомни лимит заявок", selected: [Attachment(file)], cloud: false)
    XCTAssertTrue(f.message.answer.contains("17"), f.message.answer)
    XCTAssertTrue(f.message.answer.contains("Добавить файлы"), f.message.answer)
    XCTAssertEqual(f.message.citations.first?.localRevision, file.revision)
    XCTAssertFalse(f.message.answer.contains("12"))
    XCTAssertNil(f.review)
    let values = await f.notes.values
    XCTAssertTrue(values.isEmpty)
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
    03:31 Ира — Не отправили договор.
    03:52 Ира — Не согласовали релиз.
    """, date: .now)
    let rows = AgentLine.manual(minutes).compactMap(MeetingCommitment.extract)
    XCTAssertEqual(rows.map(\.outcome), [.proposed, .ambiguous, .ambiguous, .ambiguous, .ambiguous])
    XCTAssertEqual(rows.first?.actor, "Без исполнителя")
    XCTAssertEqual(rows.first?.evidence.first?.quote, "Проверю вариант.")
  }

  func testExplicitComparisonDistinguishesManualFactFromOriginalEvidence() async throws {
    let f = AgentFixture()
    f.connect(corrected: true)
    f.stepJSON = #"{"plan":"search_memory+search_sources"}"#
    for cloud in [true, false] {
      let topic = cloud ? "«лимит заявок»" : "лимиту заявок"
      try await f.send("Сравни память проекта с источниками по \(topic)", cloud: cloud)
      let parts = f.message.answer.components(separatedBy: "**Цитаты из первоисточников**")
      XCTAssertEqual(parts.count, 2, f.message.answer)
      XCTAssertTrue(parts.first?.contains("равен 23") == true)
      XCTAssertFalse(parts.first?.contains("равен 12") == true)
      XCTAssertTrue(parts.last?.contains("равен 12") == true)
      XCTAssertFalse(parts.last?.contains("равен 23") == true)
      XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
      XCTAssertEqual(f.message.citations.map(\.segmentKey), ["p2"])
    }
    try await f.send("Сверь память проекта с первоисточниками по «другой теме»")
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertFalse(f.message.answer.contains("равен"))
    f.m.availableDocuments = []
    try await f.send("Сравни память проекта с источниками по «лимит заявок»")
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertFalse(f.message.answer.contains("равен"))
  }

  func testCorrectionsOverrideHistoricalQuotesAndDeletedSourceInvalidatesNote() async throws {
    let f = AgentFixture()
    f.connect(corrected: true)
    let request = AgentPlanInput(question: "Что решили по проекту?", model: "synthetic",
                                 allowed: [.readDocument, .searchMemory, .readTranscript, .listMeetings, .searchSources],
                                 attached: false)
    XCTAssertEqual(Set(request.options.map(\.code)), ["search_sources","search_memory"])
    XCTAssertThrowsError(try request.decode(#"{"plan":"list_meetings.1+read_transcript"}"#))
    for tool in ["search_sources", "search_memory"] {
      f.stepJSON = #"{"plan":"\#(tool)"}"#
      try await f.send("Что решили по проекту?")
      XCTAssertTrue(f.message.answer.contains("23"), f.message.answer)
      XCTAssertFalse(f.message.answer.contains("12"), f.message.answer)
      XCTAssertEqual(f.message.citations.first?.segmentKey, "p2")
      try await f.send("Что решили про лимит заявок 12?")
      XCTAssertFalse(f.message.answer.contains("равен 12"), f.message.answer)
      XCTAssertTrue(f.message.citations.isEmpty)
    }
    f.stepJSON = #"{"plan":"read_document"}"#
    try await f.send("Какой лимит заявок?", selected: [Attachment(f.doc)])
    XCTAssertTrue(f.message.answer.contains("12"), f.message.answer)
    try await f.send("Запомни лимит заявок", selected: [Attachment(f.doc)], cloud: false)
    let review = try XCTUnwrap(f.review)
    f.m.availableDocuments = []
    f.m.beginNote(review.memoryLinks, review: review)
    XCTAssertNil(f.m.memoryNote)
    XCTAssertEqual(review.failed, AgentFailure.stale.errorDescription)
  }

  func testDeadlineReleasesChatBeforeUncooperativeReaderOrPlannerReturns() async throws {
    for stuckPlanner in [true, false] {
      let f = AgentFixture()
      let delay = DelayedService()
      f.connect { _, _ in
        if !stuckPlanner { await delay.pause() }
        return [.init(id: "p2", location: "Стр. 2", text: "Лимит заявок равен 12.")]
      }
      f.planner = { _, _, _ in
        if stuckPlanner { await delay.pause() }
        return .init(content: #"{"plan":"read_document+save_memory"}"#)
      }
      let run = try await f.run("Запомни лимит заявок", selected: [Attachment(f.doc)], deadline: .milliseconds(100))
      do {
        _ = try await run.runCloud(approved: [f.m.uid])
        XCTFail("Нельзя завершить зависший план")
      } catch { XCTAssertEqual(error as? AgentFailure, .timeout) }
      let wasWaiting = await delay.release()
      XCTAssertTrue(wasWaiting, "Истёкший запрос дождался зависшего сервиса")
      for _ in 0..<5 { await Task.yield() }
      XCTAssertTrue(f.m.agentReviews.isEmpty)
      XCTAssertTrue(run.memoryLinks.isEmpty)
      f.planner = nil
    }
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

private actor DelayedService {
  private var pending: CheckedContinuation<Void, Never>?
  func pause() async {
    await withCheckedContinuation { continuation in
      pending = continuation
      Task {
        try? await Task.sleep(for: .seconds(2))
        _ = self.release()
      }
    }
  }
  func release() -> Bool {
    guard let pending else { return false }
    self.pending = nil
    pending.resume()
    return true
  }
}
