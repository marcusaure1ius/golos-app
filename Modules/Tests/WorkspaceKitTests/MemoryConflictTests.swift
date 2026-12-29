import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class MemoryConflictTests: XCTestCase {
  func testIdenticalNamesDifferentRevisionsRequireBothLinksAndClarification() async throws {
    let f = AgentFixture()
    let id = f.m.uid
    let peer = WorkspaceDocument(id: UUID(), version: UUID(), title: "Бриф", filename: "brief.md")
    let pair = [f.doc, peer]
    f.m.availableDocuments = pair
    let facts: [WorkspaceMemory.Fact] = zip(pair, [12, 23]).map { doc, amount in
      let body = "Лимит заявок равен \(amount)."
      return .init(kind: .decision, text: body, sources: [.init(source: .document(doc),
        passage: .init(id: "a", location: "Стр. 1", text: body), semantic: false, ownerID: id)], manual: true)
    }
    let original = try XCTUnwrap(f.m.knowledge)
    let allowed = Set(pair.map { WorkspaceGeneration.Source.document($0) })
    let access = WorkspaceAgentService(authorize: { owner, sources in
      guard owner == id, sources.isSubset(of: allowed) else { throw AgentFailure.restricted }
      return .init(revision: "r2", owners: [.init(id: id, name: "Проект", policy: .ask)])
    }, route: { ModelRoute(model: "test") }, plan: { _,_,_ in throw AgentFailure.restricted })
    f.m.knowledge = WorkspaceKnowledge(read: { owner, doc in
      guard owner == id, pair.contains(doc) else { throw AgentFailure.restricted }
      return [.init(id: "a", location: "Стр. 1", text: doc == pair[0] ? "Лимит заявок равен 12." : "Лимит заявок равен 23."),
              .init(id: "b", location: "Стр. 2", text: "Приложение")]
    }, lookup: original.lookup, extract: original.extract,
      generation: original.generation, agent: access, memory: WorkspaceMemory { _ in
        .init(current: facts)
      }, enqueue: original.enqueue)
    for q in ["Покажи решения из памяти проекта", "Обзор проекта"] {
      try await f.send(q, cloud: false)
      XCTAssertTrue(f.message.answer.contains("12"), f.message.answer)
      XCTAssertTrue(f.message.answer.contains("23"), f.message.answer)
      XCTAssertTrue(f.message.answer.contains("?"), f.message.answer)
      XCTAssertEqual(Set(f.message.citations.compactMap(\.document)), Set(pair))
    }
    let otherParts = pair.map { Attachment($0, passage: .init(id: "b", location: "Стр. 2", text: "Приложение")) }
    try await f.send("Обзор проекта", selected: otherParts, cloud: false)
    XCTAssertNil(f.message.status)
    XCTAssertTrue(f.message.answer.contains("Приложение"))
    XCTAssertEqual(Set(f.message.citations.compactMap(\.document)), Set(pair))
    XCTAssertFalse(f.message.answer.contains("Лимит заявок"), f.message.answer)
    XCTAssertTrue(f.message.citations.allSatisfy { $0.segmentKey != "a" })
    try await f.send("Обзор проекта", selected: pair.map { Attachment($0) }, cloud: false)
    XCTAssertTrue(f.message.answer.contains("расхождение"))
    XCTAssertEqual(Set(f.message.citations.compactMap(\.document)), Set(pair))
    f.m.availableDocuments = [peer]
    try await f.send("Покажи решения из памяти проекта", cloud: false)
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertFalse(f.message.answer.contains("12"))
    XCTAssertFalse(f.message.answer.contains("23"))
  }

  func testDifferentScopesQuestionsNegationAndDecimals() async throws {
    let base = "Лимит заявок равен 12."
    XCTAssertFalse(WorkspaceMemory.inconsistent(base, "Лимит заявок равен 12,0."))
    XCTAssertFalse(WorkspaceMemory.inconsistent(base, "Лимит заявок равен 18?"))
    XCTAssertFalse(WorkspaceMemory.inconsistent(base, "Лимит заявок на тесте равен 18."))
    XCTAssertFalse(WorkspaceMemory.inconsistent(base, "Возможно, лимит заявок равен 18."))
    XCTAssertFalse(WorkspaceMemory.inconsistent("Рассмотрим 20 предложений", "Рассмотрим 15 предложений"))
    XCTAssertTrue(WorkspaceMemory.inconsistent("Лимит заявок — 12", "Лимит заявок — 18"))
    XCTAssertTrue(WorkspaceMemory.inconsistent("Признаки считаем онлайн.", "Признаки не считаем онлайн."))
  }
}
