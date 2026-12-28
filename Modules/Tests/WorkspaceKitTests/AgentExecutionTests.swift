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
}
