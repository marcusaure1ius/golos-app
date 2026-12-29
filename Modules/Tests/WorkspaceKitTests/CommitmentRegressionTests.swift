import XCTest
@testable import WorkspaceKit

@MainActor final class CommitmentRegressionTests: XCTestCase {
  func testReleaseNumbersRemainSeparateFromEachOtherAndFromExplicitDeadlines() async throws {
    let f = AgentFixture()
    let moment = try XCTUnwrap(TaskDeadline.date("2028-01-10"))
    f.m.meetings = [Minutes(name: "Версии", text: """
    00:01 Оля — Подготовлю релиз 2.1.
    00:02 Оля — Подготовлю релиз 2.2.
    00:03 Оля — Обновлю схему 3.4 к 02.02.
    00:04 Оля — Согласую бюджет 2.05.
    """, date: moment)]
    try await f.send(AgentFixture.compare, cloud: false)
    let drafts = try XCTUnwrap(f.review?.edits.map(\.draft), f.message.answer)
    XCTAssertEqual(Set(drafts.map(\.title)), ["Подготовить релиз 2.1", "Подготовить релиз 2.2",
      "Обновить схему 3.4", "Согласовать бюджет 2.05"], "Номер версии нельзя интерпретировать как срок или отбросить")
    XCTAssertEqual(drafts.filter { $0.due != TaskDeadline.none }.map(\.title), ["Обновить схему 3.4"])
    XCTAssertEqual(drafts.first(where: { $0.title == "Обновить схему 3.4" })?.due,
                   TaskDeadline.string(try XCTUnwrap(TaskDeadline.date("2028-02-02"))))
    let rows = try await f.m.analyzeProject()
    let promises = rows.rows.compactMap { row -> String? in
      guard case .missing(let title, _, _) = row.kind else { return nil }
      return title
    }
    XCTAssertEqual(Set(promises), ["Подготовить релиз 2.1", "Подготовить релиз 2.2",
      "Обновить схему 3.4", "Согласовать бюджет 2.05"])
  }

  func testNegationHomonymsCompletedAndThirdMentionOfCancelledWork() async throws {
    let f = AgentFixture()
    f.m.meetings = [Minutes(name: "Решения", text: """
    00:01 Ирина — Задачу обновить баннер отменили.
    00:02 Ирина — Обновлю баннер.
    00:03 Ирина — Обновлю баннер.
    00:04 Пётр — Подготовлю отчёт об отмене поездки.
    00:05 Вера — Не буду отправлять ведомость.
    00:06 Юля — Проверю данные.
    00:07 Марат — Если успею, согласую акт.
    00:08 Нина — Договорились не отправлять письмо.
    00:09 Нина — Возможно, покажу прототип.
    00:10 Олег — Он просил меня сказать «Проверю смету».
    00:11 Ирина — Проверить лимит уже не нужно.
    00:12 Ирина — Проверю лимит.
    """)]
    try await f.send(AgentFixture.compare, cloud: false)
    XCTAssertNil(f.message.status, f.message.answer)
    let changes = f.review?.edits.map { $0.draft.title } ?? []
    XCTAssertEqual(changes, ["Подготовить отчёт об отмене поездки"], f.message.answer)
    XCTAssertEqual(f.review?.edits.first?.draft.assignee, "Пётр")
    XCTAssertEqual(f.review?.edits.first?.draft.links.first?.stamp, "00:04")
    XCTAssertEqual(f.m.work.count, 2)
  }

  func testInflectedCancellationsAndCompletedPredicatesBlockInboxAndChat() async throws {
    for text in ["Проверю сборку.\nЗадача проверить сборку выполнена.",
                 "Отправлю протокол.\nНе буду отправлять протокол.",
                 "Подготовлю макет.\nПодготовила макет.",
                 "Согласую смету.\nЗадача согласовать смету закрыта."] {
      let f = AgentFixture()
      f.m.meetings = [.init(name: "Цикл", text: text)]
      let scan = try await f.m.analyzeProject()
      XCTAssertTrue(scan.rows.isEmpty, text)
      try await f.send(AgentFixture.compare, cloud: false)
      XCTAssertNil(f.review, f.message.answer)
    }
  }

  func testDatedClosureMatchesTaskBeforeOrAfterPredicateAndPreservesOtherWork() async throws {
    for (due, end) in [("к пятнице", "отменили"), ("до среды", "выполнена"),
                       ("к следующему понедельнику", "уже закрыта"), ("завтра", "больше не нужно"),
                       ("до 15 января 2027", "не требуется"), ("через две недели", "отменена")] {
      for outcome in [due + " " + end, end + " " + due] {
        let f = AgentFixture()
        let text = "Подготовлю договор " + due + ".\nЗадача подготовить договор " + outcome + "."
        f.m.meetings = [.init(name: "Договор", text: text)]
        let scan = try await f.m.analyzeProject()
        XCTAssertTrue(scan.rows.isEmpty, "Закрытое поручение с датой не должно возвращаться во входящие" + " · " + text)
        try await f.send(AgentFixture.compare, cloud: false)
        XCTAssertNil(f.review, text + "\n" + f.message.answer)
        let other = AgentFixture()
        other.m.meetings = [.init(name: "Договор", text: text + "\nПодготовлю смету к пятнице.")]
        let remaining = try await other.m.analyzeProject()
        XCTAssertEqual(remaining.rows.count, 1, text)
        guard case .missing("Подготовить смету", _, _)? = remaining.rows.first?.kind else {
          XCTFail("Не сохранилось независимое поручение · " + text)
          continue
        }
        try await other.send(AgentFixture.compare, cloud: false)
        XCTAssertEqual(other.review?.edits.map(\.draft.title), ["Подготовить смету"], text)
      }
    }
  }

  func testCancellationInLongReplyPreventsChatAndInboxProposals() async throws {
    let cancellation = "Задачу подготовить договор отменили."
    let context = "Далее обсуждали сроки поставки. "
    for length in [130, 560, 561, 1_100, 1_111, 2_430] {
      let padding = String(repeating: context, count: 100).prefix(length - cancellation.count - 2)
      for reply in [cancellation + " " + padding + ".", padding + ". " + cancellation] {
        let f = AgentFixture()
        f.m.meetings = [.init(name: "Цикл", text: "Подготовлю договор.\n" + reply)]
        let scan = try await f.m.analyzeProject()
        XCTAssertTrue(scan.rows.isEmpty, "inbox, \(reply.count) characters")
        try await f.send(AgentFixture.compare, cloud: false)
        XCTAssertNil(f.message.status)
        XCTAssertNil(f.review, "chat, \(reply.count) characters")
      }
    }
  }

  func testBrokenPunctuationRequiresReviewButAnIntactLongInstructionRetainsBothSpeakers() async throws {
    for broken in [true, false] {
      let f = AgentFixture()
      let title = "Согласовать протокол по приёмке и согласованию условий запуска для всех подразделений"
      let suffix = broken ? ". по приёмке и согласованию условий запуска для всех подразделений."
                          : " по приёмке и согласованию условий запуска для всех подразделений."
      f.m.meetings = [.init(name: "Цикл", text: "01:15 Лев — Подготовлю смету.\n01:32 Мария — Согласую протокол" + suffix)]
      let scan = try await f.m.analyzeProject()
      XCTAssertEqual(scan.rows.count, broken ? 1 : 2)
      try await f.send(AgentFixture.compare, cloud: false)
      let edits = try XCTUnwrap(f.review?.edits)
      XCTAssertEqual(edits.map { $0.draft.title }, broken ? ["Подготовить смету"] : ["Подготовить смету", title])
      XCTAssertEqual(edits.map { $0.draft.assignee }, broken ? ["Лев"] : ["Лев", "Мария"])
      if broken { XCTAssertTrue(f.message.answer.contains("Нужно уточнить")) }
    }
  }

  func testSkippedClauseCannotApproveButLongNeutralDiscussionDoesNotHideValidWork() async throws {
    for readable in [true, false] {
      let f = AgentFixture()
      let tail = readable ? String(repeating: "Далее обсуждали сроки поставки. ", count: 29)
        : String(repeating: "слово ", count: 100) + "Задачу подготовить договор отменили."
      f.m.meetings = [.init(name: "Цикл", text: "Подготовлю договор.\n" + tail)]
      let scan = try await f.m.analyzeProject()
      XCTAssertEqual(scan.rows.count, readable ? 1 : 0)
      try await f.send(AgentFixture.compare, cloud: false)
      XCTAssertEqual(f.review?.edits.count ?? 0, readable ? 1 : 0)
      if !readable { XCTAssertTrue(f.message.detail?.contains("частично") == true) }
    }
  }

  func testLastLineCanCancelAnEarlierCommitmentEvenBeyondTheReadingLimit() async throws {
    for count in [3_000, 3_001] {
      let f = AgentFixture()
      var transcript = ["00:01 Анна — Подготовлю договор."]
      transcript += [String](repeating: "Далее по повестке.", count: 2_999)
      if count > 3_000 { transcript.append("Задачу подготовить договор отменили.") }
      f.m.meetings = [Minutes(name: "Длинная", text: transcript.joined(separator: "\n"))]
      try await f.send(AgentFixture.compare, cloud: false)
      XCTAssertNil(f.message.status, f.message.answer)
      XCTAssertEqual(f.review?.edits.count ?? 0, count == 3_000 ? 1 : 0, "Последняя строка отменяет поручение за границей окна чтения" + " · " + f.message.answer)
      if count == 3_001 { XCTAssertTrue(f.message.detail?.contains("частично") == true) }
    }
  }
}
