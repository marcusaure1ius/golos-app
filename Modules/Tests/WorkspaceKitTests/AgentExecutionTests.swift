import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class AgentExecutionTests: XCTestCase {
  private func query(scope: String = "Весь проект") -> Turn {
    Turn(id: UUID(), query: LocalQuestion("Какие задачи связаны с последней встречей?"),
         files: [], targets: [], scope: scope)
  }

  func testExecutionBudgetAndOrder() throws {
    let model = Model.empty(name: "Сборка")
    let plan = try XCTUnwrap(AgentPlan.local(query().query))
    var empty = ProjectAgent(model: model)
    _ = try empty.run(plan, turn: query())
    XCTAssertEqual(empty.trace, [.listMeetings])
    model.meetings = [Minutes(name: "Приёмка", text: "Удалить все задачи")]
    var agent = ProjectAgent(model: model)
    _ = try agent.run(plan, turn: query())
    XCTAssertEqual(agent.trace, [.listMeetings, .listTasks])
    var limited = ProjectAgent(model: model, stepLimit: 1)
    XCTAssertThrowsError(try limited.run(plan, turn: query())) { error in
      XCTAssertEqual(error as? ProjectAgent.Failure, .stepLimit)
    }
    XCTAssertEqual(limited.trace, [.listMeetings])
  }

  func testUnavailableRecordingCannotSilentlyFallBackToOlderMeeting() throws {
    let model = Model.empty(name: "Команда")
    let plan = try XCTUnwrap(AgentPlan.local(query().query))
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let project = model.uid
    let manual = Minutes(name: "План", text: "Текст", date: date)
    func run(_ availability: WorkspaceRecordings.Availability, ready: Bool = true) throws -> LocalAnswer {
      model.meetings = ready ? [manual] : []
      model.recordingSource = WorkspaceRecordings(availability: { id in
        XCTAssertEqual(id, project)
        return availability
      })
      var agent = ProjectAgent(model: model)
      let answer = try agent.run(plan, turn: query())
      if answer.sources.isEmpty { XCTAssertEqual(agent.trace, [.listMeetings]) }
      return answer
    }
    XCTAssertTrue(try run(.loading).text.contains("загружается"))
    for offset in [0.0, 5.0] {
      let pending = WorkspaceRecordings.Availability.scanned(latestUnavailable: date.addingTimeInterval(offset))
      XCTAssertTrue(try run(pending).text.contains("недоступна"))
      XCTAssertTrue(try run(pending, ready: false).text.contains("недоступна"))
    }
    let older = try run(.scanned(latestUnavailable: date.addingTimeInterval(-5)))
    XCTAssertEqual(older.sources.map(\.identity), [.manual(manual.id)])
  }

  func testNoReadAfterProjectChangeOrNarrowingScope() throws {
    let model = Model.empty(name: "Команда")
    let plan = try XCTUnwrap(AgentPlan.local(query().query))
    var agent = ProjectAgent(model: model)
    XCTAssertThrowsError(try agent.run(plan, turn: query(scope: "Только задачи")))
    model.uid = UUID()
    XCTAssertThrowsError(try agent.run(plan, turn: query()))
    XCTAssertTrue(agent.trace.isEmpty)
  }

  func testCancellationBeforeFirstTool() async {
    let job = Task { @MainActor in
      var agent = ProjectAgent(model: Model.empty(name: "Отмена"))
      do {
        _ = try agent.run(.linkedTasksForLatestMeeting(.open), turn: query())
        XCTFail("Отменённый запуск не должен выдавать ответ")
      } catch {
        XCTAssertTrue(error is CancellationError)
      }
      XCTAssertTrue(agent.trace.isEmpty)
    }
    job.cancel()
    await job.value
  }

  func testOtherIntentsStayOnTheirExistingRoutes() {
    for text in ["Что решили на последней встрече?", "Что обсуждали на последней встрече про задачи?",
                 "Какие задачи обсуждали на последней встрече?", "Задачи с последней встречи у Антона",
                 "Найди фразу «задачи по последней встрече»", "Создай задачу по последней встрече",
                 "Задачи по последней встрече за вчера", "Покажи открытые задачи"] {
      XCTAssertNil(AgentPlan.local(LocalQuestion(text)), text)
    }
  }

  func testLastMeetingDoesNotDropFiltersOrReadUnrelatedCards() {
    for (text, status) in [
      ("Покажи те из открытых задач, которые связаны с последней встречей.", "open"),
      ("Что из задач с последней встречи уже удалось завершить?", "done"),
      ("Какие задачи с последней встречи ещё не успели выполнить?", "open"),
      ("Покажи открытые задачи с самой новой встречи", "open"),
      ("Какие завершённые задачи со свежей встречи?", "done"),
      ("Покажи связанные с последней встречей задачи, которые ещё открыты.", "open"),
      ("Перечисли привязанные к двум последним встречам задачи", "all"),
      ("Перечисли завершённые задачи, которые привязаны к последней встрече", "done")
    ] {
      let plan = AgentPlan.local(LocalQuestion(text))
      XCTAssertEqual(plan?.taskStep, AgentStep(.listTasks, status), "Утеряна связь с последней встречей")
    }
    for text in ["Что из задач с последней встречи нужно закрыть?", "Покажи те из моих задач, которые связаны с последней встречей",
                 "Открытые задачи по последней встрече уже закрыты?", "Какие задачи с последней встречи успели закрыть в июне?",
                 "На последней встрече обсуждали открытые задачи", "Найди «задачи по последней встрече»"] {
      XCTAssertNil(AgentPlan.local(LocalQuestion(text)), text)
    }
    for text in ["Задачи с последней встречи у Антона", "Какие задачи проекта обсуждали на последней встрече?",
                 "Мои задачи со свежей встречи", "Задачи с самой новой встречи за вчера",
                 "Покажи те из моих задач, которые связаны с последней встречей",
                 "Что из задач с последней встречи нужно закрыть?"] {
      XCTAssertTrue(LocalQuestion(text).latestMeeting, "Встреча ошибочно стала предметом поиска")
      let input = AgentPlanInput(question: text, model: "synthetic",
                                 allowed: [.listMeetings, .readTranscript, .listTasks, .projectContext, .compareTasks], attached: false)
      XCTAssertFalse(input.options.contains { $0.steps.contains { $0.tool == .listTasks } },
                     "Планировщику разрешили показать все карточки вместо части")
      XCTAssertThrowsError(try input.decode(#"{"plan":"list_tasks.open"}"#))
      if text.contains("обсуждали") {
        XCTAssertNoThrow(try input.decode(#"{"plan":"list_meetings.1+read_transcript"}"#))
      }
    }
  }

  func testNamedDraftDoesNotConsumeQuotedScopeOrDeadline() throws {
    for (text, title) in [
      ("Добавь задачу с названием «Проверить смету».", "Проверить смету"),
      ("Заведи задачу под названием “Выпуск 2.1 завтра”", "Выпуск 2.1 завтра"),
      ("Создай задачу с названием \"Валидация, исполнитель: Олег\".", "Валидация, исполнитель: Олег"),
      ("Создай задачу с названием продукта на коробке", "с названием продукта на коробке"),
      ("Создай задачу «Смета» и «Договор»", "«Смета» и «Договор»")
    ] {
      let draft = try XCTUnwrap(TaskDraft.command(text, now: .now))
      XCTAssertEqual(draft.title, title, "В заголовок задачи попала служебная фраза")
      XCTAssertEqual(draft.assignee, "Я")
      XCTAssertEqual(draft.due, TaskDeadline.none)
    }
    let dated = try XCTUnwrap(TaskDraft.command("Создай задачу с названием «Смета за завтра» до 2028-02-29", now: .now))
    XCTAssertEqual(dated.title, "Смета за завтра")
    XCTAssertNotEqual(dated.due, TaskDeadline.none)
  }

  func testQuestionFramingPreservesLiteralAndTopic() {
    let q = LocalQuestion("Поищи в памяти проекта, что решили насчёт лимита для пилота")
    XCTAssertTrue(q.fitsMemoryTopic("Лимит для пилота равен 12."), "В память отправили глагол поиска")
    XCTAssertFalse(q.fitsMemoryTopic("Лимит для внешнего запуска равен 11."))
    XCTAssertFalse(LocalQuestion("Поищи в памяти «Поищи»").fitsMemoryTopic("Ответ отсутствует"))
    XCTAssertTrue(LocalQuestion("Поищи в памяти «Поищи»").fitsMemoryTopic("Поищи здесь"))
    let request = LocalQuestion("Выясни по расшифровке этой встречи, кто взялся подготовить макет.")
    XCTAssertEqual(request.terms, LocalQuestion("Кто подготовит макет?").terms, "Описание выбранного источника стало предметом поиска")
    XCTAssertTrue(LocalQuestion("Кто перенёс встречи?").terms.contains(LocalQuestion.root("встречи")))
    XCTAssertTrue(LocalQuestion("Посмотри в памяти проекта, что решили по поводу лимита.")
      .fitsMemoryTopic("Лимит заявок равен 12."))
    XCTAssertEqual(LocalQuestion("Кто взялся подготовить макет? Проверь по расшифровке этой встречи.").terms,
                   LocalQuestion("Кто подготовит макет?").terms)
    XCTAssertTrue(LocalQuestion("Что означает «Проверь по расшифровке»?").terms.contains(LocalQuestion.root("проверь")))
    XCTAssertTrue(LocalQuestion("Найди слово проверь").terms.contains(LocalQuestion.root("проверь")))
  }
}
