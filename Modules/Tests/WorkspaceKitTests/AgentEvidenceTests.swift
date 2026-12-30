import Foundation
import XCTest
@testable import WorkspaceKit

/// Four meetings share a title and timecode. Only the source identity and
/// the transcript segment can tell which promise belongs to the new task.
@MainActor final class AgentEvidenceTests: XCTestCase {
  private let topics = [
    ["датчик", "чертёж", "маршрут"], ["экспозицию", "афишу", "экскурсию"],
    ["температуру", "контейнер", "доставку"], ["расписание", "инструкцию", "площадку"],
    ["показания", "формулу", "выезд"], ["билет", "смету", "трансфер"],
    ["уровень воды", "инструмент", "график дежурств"], ["камеру", "выпуск", "съёмку"],
    ["стенд", "каталог", "регламент"], ["карты", "снаряжение", "трассу"],
    ["реестр", "копию", "макет письма"], ["крепление", "образец", "монтаж"]
  ]
  private let names = ["Кира", "Степан", "Марат", "Дина", "Леонид", "Милана",
                       "Зоя", "Павел", "Елена", "Матвей", "Надежда", "Илья"]
  private let orders = [[0, 1, 2, 3], [3, 2, 1, 0], [2, 0, 3, 1], [1, 3, 0, 2]]

  func testSameTitleAndTimecodePreserveTheActualMeeting() async throws {
    var cases = Set<String>()
    var mismatches = [String]()
    for topic in topics.indices {
      for absent in 0..<3 {
        for order in orders.indices {
          for scripted in [false, true] {
            let (id, exact) = try await check(topic, absent: absent, order: order, scripted: scripted)
            if !exact { mismatches.append(id) }
            XCTAssertTrue(cases.insert(id).inserted, id)
          }
        }
      }
    }
    XCTAssertEqual(cases.count, 288)
    XCTAssertTrue(mismatches.isEmpty,
      "Сохранённая задача ссылается на другую одноимённую встречу · \(mismatches.count) · \(mismatches.prefix(6))")
    if mismatches.isEmpty { print("AGENT_EVIDENCE " + cases.sorted().joined(separator: " ")) }
  }

  private func check(_ topic: Int, absent: Int, order: Int, scripted: Bool) async throws -> (id: String, exact: Bool) {
    // Record the inputs actually exercised, not the intended loop indices.
    let id = "\(topic)/\(absent)/\(order)/\(scripted ? "scripted" : "local")"
    let fixture = AgentFixture()
    let model = fixture.m
    let item = topics[topic]
    let titles = ["Проверить " + item[0], "Подготовить " + item[1], "Согласовать " + item[2]]
    let promises = ["Проверю " + item[0], "Подготовлю " + item[1], "Согласую " + item[2]]
    let speakers = (0..<3).map { names[(topic + $0 * 5) % names.count] }
    let stamp = String(format: "%02d:%02d", topic + 1, (topic * 13 + 7) % 60)
    let lines = ["Никита — Отправлю закрытый архив."] + (0..<3).map { speakers[$0] + " — " + promises[$0] + "." }
    let date = Date(timeIntervalSince1970: 1_692_200_000 + Double(topic * 718_300))
    let meetings = lines.indices.map { i in
      let intro = i.isMultiple(of: 2) ? "00:01 Кирилл — Добрый день.\n" : ""
      return Minutes(name: "Ежедневная встреча", text: intro + stamp + " " + lines[i],
                     date: date.addingTimeInterval(Double(i * 86_400)))
    }
    // Vary input order independently of recency. The oldest meeting is a
    // distractor and the other two promises already have cards.
    model.meetings = orders[order].map { meetings[$0] }
    model.about = "Пилот участка \(topic)"
    model.high = 813 + topic * 19 + order * 2
    let nextID = model.high + 1
    model.work = (0..<3).filter { $0 != absent }.enumerated().map { offset, index in
      Work(id: nextID - 2 + offset, name: titles[index], stage: offset == 0 ? .doing : .done,
           who: speakers[index], prefix: "T")
    }
    if !order.isMultiple(of: 2) { model.work.reverse() }
    let before = model.work
    fixture.stepJSON = AgentFixture.comparisonPlan
    try await fixture.send(AgentFixture.compare, cloud: scripted)
    let answer = fixture.message
    XCTAssertNil(answer.status, id)
    XCTAssertEqual(fixture.calls, scripted ? 1 : 0, id)
    XCTAssertEqual(model.work, before, id)
    XCTAssertFalse(answer.answer.contains("закрытый архив"), id)
    for title in titles { XCTAssertTrue(answer.answer.contains(title), id) }
    let links = answer.citations.filter { $0.meetingID != nil }
    XCTAssertEqual(links.count, 3, id)
    for i in 1...3 {
      let link = try XCTUnwrap(links.first { $0.meetingID == meetings[i].id }, id)
      XCTAssertEqual(link.stamp, stamp, id)
      XCTAssertEqual(link.segmentKey, i.isMultiple(of: 2) ? "text#1" : "text#0", id)
    }
    XCTAssertEqual(Set(answer.citations.compactMap(\.taskID)), Set(before.map(\.id)), id)
    let review = try XCTUnwrap(fixture.review, id)
    XCTAssertEqual(review.selected.count, 1, id)
    let change = try XCTUnwrap(review.selected.first, id)
    XCTAssertNil(change.before, id)
    XCTAssertEqual(change.draft.title, titles[absent], id)
    XCTAssertEqual(change.draft.assignee, speakers[absent], id)
    let target = meetings[absent + 1].id
    let source = try XCTUnwrap(links.first { $0.meetingID == target }, id)
    XCTAssertEqual(change.draft.links, [source], id)

    await review.apply(to: model)
    await review.apply(to: model)
    let data = try JSONEncoder().encode(ProjectData(model))
    let restored = try JSONDecoder().decode(ProjectData.self, from: data).restore()
    XCTAssertEqual(restored.work.count, 3, id)
    XCTAssertEqual(Array(restored.work.prefix(2)), before, id)
    let card = try XCTUnwrap(restored.work.last, id)
    XCTAssertEqual(card.id, nextID, id)
    XCTAssertEqual(card.name, titles[absent], id)
    XCTAssertEqual(card.who, speakers[absent], id)
    let saved = try XCTUnwrap(card.links?.first, id)
    XCTAssertEqual(card.links?.count, 1, id)
    XCTAssertEqual(saved.stamp, stamp, id)
    XCTAssertEqual(saved.segmentKey, source.segmentKey, id)
    XCTAssertEqual(card.provenance, [source], id)

    let snapshot = restored.work
    restored.threads[0].draft = AgentFixture.compare
    restored.send(using: .local)
    if let turn = restored.responding { await restored.answerTasks[turn]?.value }
    let reply = try XCTUnwrap(restored.threads[0].messages.last, id)
    XCTAssertNotEqual(reply.id, answer.id, id)
    XCTAssertNil(reply.status, id)
    XCTAssertTrue(restored.agentReviews.isEmpty, id)
    XCTAssertEqual(restored.work, snapshot, id)
    XCTAssertTrue(reply.citations.contains { $0.taskID == nextID }, id)
    return (id, saved.meetingID == target)
  }
}
