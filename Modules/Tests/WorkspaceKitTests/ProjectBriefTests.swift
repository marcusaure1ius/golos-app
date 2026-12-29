import Foundation
import XCTest
@testable import WorkspaceKit

/// Go through a real turn. The server-facing fixture contains a second owner's
/// valid-looking evidence, deliberately using the same title and paragraph id.
@MainActor final class ProjectBriefTests: XCTestCase {
  func testInactiveProjectMenuKeepsItsAdvertisedMeetingAfterSelection() async throws {
    let l = Library()
    defer { l.pending?.cancel() }
    let f = AgentFixture()
    let active = Model.empty(name: "Первый")
    active.scope = "Весь проект"
    l.projects = [active, f.m]
    l.active = 0
    f.m.host = l
    f.m.scope = "Только задачи"
    f.m.scopeMeeting = f.m.meetings[1].id
    f.m.scope = "Только встреча"
    XCTAssertEqual(f.m.briefMenuTitle, "Сводка по встрече")
    l.startProjectBrief(in: f.m)
    let id = try XCTUnwrap(f.m.threads[f.m.current].messages.last?.id)
    await f.m.answerTasks[id]?.value
    XCTAssertTrue(l.m === f.m)
    XCTAssertEqual(f.m.defaultScope, "Только задачи")
    XCTAssertEqual(f.m.scopeMeeting, f.m.meetings[1].id)
    XCTAssertEqual(f.m.scope, "Только встреча")
    XCTAssertEqual(Set(f.message.citations.compactMap(\.meetingID)), [f.m.meetings[1].id])
    XCTAssertFalse(f.message.citations.isEmpty)
    XCTAssertTrue(f.message.citations.allSatisfy { $0.meetingID != nil })
  }

  func testMenuBriefNeverWidensTheChosenScopeOrMutatesFollowingQuestions() async throws {
    let f = AgentFixture()
    f.m.scope = "Только задачи"
    f.m.threads[f.m.current].draft = "Сохранить отдельно"
    f.m.startProjectBrief()
    let id = try XCTUnwrap(f.m.threads[f.m.current].messages.last?.id)
    await f.m.answerTasks[id]?.value
    XCTAssertEqual(f.m.defaultScope, "Только задачи")
    XCTAssertEqual(f.m.scope, "Только задачи")
    XCTAssertEqual(f.message.responseScope, "Только задачи")
    XCTAssertFalse(f.message.citations.isEmpty)
    XCTAssertTrue(f.message.citations.allSatisfy { $0.taskID != nil })
    XCTAssertEqual(f.m.threads.first?.draft, "Сохранить отдельно")
    f.m.scopeMeeting = f.m.meetings[1].id
    f.m.scope = "Только встреча"
    f.m.startProjectBrief()
    let next = try XCTUnwrap(f.m.threads[f.m.current].messages.last?.id)
    await f.m.answerTasks[next]?.value
    XCTAssertEqual(f.m.scopeMeeting, f.m.meetings[1].id)
    XCTAssertEqual(f.m.defaultScope, "Только задачи")
    XCTAssertEqual(f.m.scope, "Только встреча")
    XCTAssertEqual(Set(f.message.citations.compactMap(\.meetingID)), [f.m.meetings[1].id])
    XCTAssertTrue(f.message.citations.allSatisfy { $0.meetingID != nil })
    f.m.scope = "Все проекты"
    f.m.startProjectBrief()
    let last = try XCTUnwrap(f.m.threads[f.m.current].messages.last?.id)
    await f.m.answerTasks[last]?.value
    XCTAssertEqual(f.m.defaultScope, "Только задачи")
    XCTAssertEqual(f.m.scope, "Все проекты")
    XCTAssertEqual(f.message.responseScope, "Весь проект")
    XCTAssertNil(f.message.status)
    XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
  }

  func testSameQuestionInThreeScopesDoesNotCarryEarlierEvidence() async throws {
    let f = AgentFixture()
    let question = "Дай сводку по проекту"
    try await f.send(question, cloud: false)
    let all = f.message
    XCTAssertNil(all.status)
    XCTAssertTrue(all.answer.contains("Тестовый проект"))
    XCTAssertTrue(all.answer.contains("Юля"))
    XCTAssertTrue(all.answer.contains("Лимит заявок равен 12"))
    XCTAssertTrue(all.citations.contains { $0.taskID != nil })
    XCTAssertTrue(all.citations.contains { $0.meetingID == f.m.meetings.last?.id })
    XCTAssertTrue(all.citations.contains { $0.document == f.doc })
    XCTAssertFalse(all.answer.contains("ЧУЖОЙ"))
    XCTAssertTrue(all.detail?.contains("проект") == true)
    f.m.scope = "Только задачи"
    let recordings = f.m.recordingSource
    f.m.recordingSource = .init(list: { _ in XCTFail("Область задач не разрешает чтение списка встреч"); return [] })
    try await f.send(question, cloud: false)
    f.m.recordingSource = recordings
    XCTAssertNil(f.message.status)
    XCTAssertFalse(f.message.citations.isEmpty)
    XCTAssertTrue(f.message.citations.allSatisfy { $0.taskID != nil })
    XCTAssertFalse(f.message.answer.contains("Тестовый проект"))
    XCTAssertFalse(f.message.answer.contains("Лимит заявок"))
    f.m.scope = "Весь проект"
    let meeting = f.m.meetings[1]
    try await f.send(question, selected: [Attachment(meeting)], cloud: false)
    XCTAssertTrue(f.message.answer.contains("Проверю данные"))
    XCTAssertEqual(Set(f.message.citations.compactMap(\.meetingID)), [meeting.id])
    XCTAssertTrue(f.message.citations.allSatisfy { $0.meetingID == meeting.id })
    XCTAssertFalse(f.message.answer.contains("Лимит заявок"))
    XCTAssertFalse(f.message.answer.contains("Тестовый проект"))
    XCTAssertEqual(f.calls, 0)
  }

  func testRefreshAfterDeletionDropsPreviousAnswersAndCorrectedText() async throws {
    let f = AgentFixture()
    f.connect(corrected: true)
    f.stepJSON = #"{"plan":"get_project_context"}"#
    try await f.send("Собери контекст проекта")
    XCTAssertTrue(f.message.answer.contains("Лимит заявок равен 23"))
    XCTAssertFalse(f.message.answer.contains("Лимит заявок равен 12"))
    XCTAssertFalse(f.message.answer.contains("ЧУЖОЙ"))
    f.m.availableDocuments = []
    f.m.meetings.removeAll()
    f.m.work.removeAll()
    try await f.send("Собери контекст проекта")
    XCTAssertNil(f.message.status)
    XCTAssertFalse(f.message.answer.contains("Лимит заявок"))
    XCTAssertFalse(f.message.answer.contains("Проверю данные"))
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertEqual(f.calls, 2)
  }

  func testEmptySecondAnswerCannotWidenTheNextFollowUp() async throws {
    let f = AgentFixture()
    let pin = try XCTUnwrap(AgentLine.manual(f.m.meetings[1]).last?.source)
    try await f.send("Найди «Обновлю баннер»", selected: [pin], cloud: false)
    try await f.send("А где квазипульсар?", cloud: false)
    XCTAssertEqual(f.message.selectedSources, [pin])
    XCTAssertTrue(f.message.citations.isEmpty && f.message.files.isEmpty)
    try await f.send("А кто проверит данные?", cloud: false)
    XCTAssertEqual(f.message.selectedSources, [pin])
    XCTAssertFalse(f.message.answer.contains("Проверю данные"), f.message.answer)
    XCTAssertFalse(f.message.citations.contains { $0.segmentKey == "text#0" }, "Пустой ответ не должен расширять область следующего вопроса")
  }

  func testDirectPhraseLookupCannotQuoteTheRecordingLineNextToThePin() async throws {
    let f = AgentFixture()
    let call = WorkspaceRecording(id: "call", name: "Планёрка", date: .now)
    let lines = [
      WorkspaceLine(time: "00:08", speaker: "Я", text: "Обсудили график", key: "8.0#0"),
      WorkspaceLine(time: "00:09", speaker: "Аня", text: "Смету утвердили", key: "9.0#1")
    ]
    f.m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in lines })
    let pin = Attachment(call, line: lines[0])
    try await f.send("Найди по фразе «Смету утвердили»", selected: [pin], cloud: false)
    XCTAssertEqual(f.message.files, [pin])
    XCTAssertFalse(f.message.answer.contains("> Смету утвердили"), f.message.answer)
    XCTAssertFalse(f.message.citations.contains { $0.segmentKey == "9.0#1" }, "Нельзя цитировать соседнюю реплику вне выделения")
    XCTAssertTrue(f.message.answer.contains("не нашёл"), f.message.answer)
    try await f.send("Найди по фразе «Обсудили график»", selected: [pin], cloud: false)
    XCTAssertTrue(f.message.answer.contains("Обсудили график"), f.message.answer)
    XCTAssertFalse(f.message.answer.contains("не нашёл"))
  }

  func testInvalidRecordedRangesNeverFallBackToTheirParentUtterance() throws {
    let call = WorkspaceRecording(id: "range", name: "Календарь", date: .now)
    let line = WorkspaceLine(time: "01:08", speaker: "Юля", text: " 🔑 Код 511. Список готов. Конец. ", key: "68.0#1")
    let hit = WorkspaceMatch(source: .recording(id: call.id, start: 68),
        passage: .init(id: "checked", location: "01:08", text: "Список готов."), semantic: false)
    let table = TranscriptMatches(lines: [line], indexed: true)
    let pin = try XCTUnwrap(table.link(hit, in: call, revision: "r1"))
    let snapshot = ReadTranscript(lines: [line], revision: "r1")
    XCTAssertEqual(try snapshot.scoped(to: pin, in: call).map(\.text), ["Список готов."])
    var legacy = pin
    legacy.recordingRange = nil
    XCTAssertThrowsError(try snapshot.scoped(to: legacy, in: call))
    var swapped = pin
    swapped.recordingFragment = "other"
    XCTAssertThrowsError(try snapshot.scoped(to: swapped, in: call))
    let revised = WorkspaceLine(time: line.time, speaker: "Юля", text: "Новый код. Список готов.", key: line.key)
    XCTAssertThrowsError(try ReadTranscript(lines: [revised], revision: "r1").scoped(to: pin, in: call))
    XCTAssertThrowsError(try ReadTranscript(lines: [line], revision: "r2").scoped(to: pin, in: call))
    let ambiguous = ReadTranscript(lines: [line, line], revision: "r1")
    XCTAssertThrowsError(try ambiguous.scoped(to: pin, in: call))
    let data = try JSONEncoder().encode(pin)
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
    var range = try XCTUnwrap(json["recordingRange"] as? [String:Any])
    range["length"] = Int.max
    json["recordingRange"] = range
    let oversized = try JSONDecoder().decode(Attachment.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertThrowsError(try snapshot.scoped(to: oversized, in: call))
  }

  func testOnlyTheSelectedSubrangeCanReachTheBriefSearchAndAgent() async throws {
    let f = AgentFixture()
    let call = WorkspaceRecording(id: "shared", name: "Планёрка", date: .now)
    let lines = [
      WorkspaceLine(time: "01:08", speaker: "Я", text: "Другой участник.", key: "68.0#0"),
      WorkspaceLine(time: "01:08", speaker: "Участник", text: "Секция семь. Можно входить. Код 511.", key: "68.0#1")
    ]
    f.m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in lines })
    f.connect(recordingID: call.id)
    let hit = WorkspaceMatch(source: .recording(id: call.id, start: 68),
                             passage: .init(id: "quote", location: "01:08", text: "Можно входить."),
                             semantic: false, ownerID: f.m.uid)
    let matches = try await f.m.resolvedMatches([hit], within: [f.m.uid])
    let pin = try XCTUnwrap(matches.first ?? nil)
    XCTAssertEqual(pin.recordingFragment, "quote")
    let encoded = try JSONEncoder().encode(pin)
    XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Можно входить."))
    let restored = try JSONDecoder().decode(Attachment.self, from: encoded)
    for query in ["Дай сводку по проекту", "Найди по фразе «Можно входить»", "Найди «Можно входить»"] {
      try await f.send(query, selected: [restored], cloud: false)
      XCTAssertTrue(f.message.answer.contains("Можно входить."), f.message.answer)
      XCTAssertFalse(f.message.answer.contains("Секция семь"), "Фрагмент за пределами выделения попал в сводку" + " · " + f.message.answer)
      XCTAssertFalse(f.message.answer.contains("Код 511"), f.message.answer)
      XCTAssertTrue(f.message.citations.allSatisfy { $0.recordingFragment == "quote" })
      XCTAssertEqual(f.message.selectedSources, [restored])
    }
    try await f.send("Найди по фразе «Секция семь»", selected: [restored], cloud: false)
    XCTAssertTrue(f.message.answer.contains("не нашёл"), f.message.answer)
    XCTAssertTrue(f.message.citations.isEmpty)
    let run = try await f.run("Найди «Можно входить»", selected: [restored])
    try await run.readTranscripts()
    XCTAssertEqual(run.lines.map(\.text), ["Можно входить."])
    XCTAssertEqual(run.lines.map(\.source.recordingFragment), ["quote"])
    XCTAssertFalse(run.sections.joined().contains("Секция семь"))
    XCTAssertFalse(restored.includesPassage(Attachment(call, line: lines[1])))
  }

  func testFollowUpCannotExpandAPinnedUtteranceToTheWholeTranscript() async throws {
    let f = AgentFixture()
    let pin = try XCTUnwrap(AgentLine.manual(f.m.meetings[1]).last?.source)
    try await f.send("Найди «Обновлю баннер»", selected: [pin], cloud: false)
    XCTAssertTrue(f.message.answer.contains("Обновлю баннер"), f.message.answer)
    try await f.send("А кто проверит данные?", cloud: false)
    XCTAssertEqual(f.message.selectedSources?.map(\.segmentKey), ["text#1"])
    XCTAssertFalse(f.message.answer.contains("Проверю данные"))
    XCTAssertFalse(f.message.answer.contains("Юля"))
    XCTAssertFalse(f.message.citations.contains { $0.segmentKey == "text#0" })
  }

  func testPinnedChunksCannotAnswerFromADifferentPassageOfTheSameSource() async throws {
    let f = AgentFixture()
    let line = try XCTUnwrap(AgentLine.manual(f.m.meetings[1]).last?.source)
    let doc = LocalDoc(url: URL(fileURLWithPath: "/test/регламент.md"),
                       text: "Стоимость билета 3500 рублей.\nПлощадка открывается в восемь.",
                       status: "В индексе", managed: true)
    f.m.docs = [doc]
    var part = Attachment(doc)
    part.segmentKey = "text#1"
    let page = Attachment(f.doc, passage: .init(id: "p3", location: "Стр. 3", text: "Приложение"))
    for (source, forbidden) in [(line, "Проверю данные"), (part, "Стоимость билета"), (page, "Лимит заявок")] {
      try await f.send("Найди «\(forbidden)»", selected: [source], cloud: false)
      XCTAssertFalse(f.message.citations.contains { $0.segmentKey != source.segmentKey }, f.message.answer)
      XCTAssertTrue(f.message.citations.isEmpty, f.message.answer)
      XCTAssertFalse(f.message.answer.contains(forbidden), f.message.answer)
      let run = try await f.run("Найди «\(forbidden)»", selected: [source])
      if source.kind == .meeting { try await run.readTranscripts() } else { try await run.readDocuments() }
      f.m.stopReply(run.turn.id)
      XCTAssertTrue(run.references.isEmpty, run.sections.joined(separator: "\n"))
    }
    try await f.send("Найди «Площадка открывается»", selected: [part], cloud: false)
    // Local search keeps an exact attachment on the user's message. The
    // response must quote the selected text without duplicating the chip.
    XCTAssertEqual(f.message.files, [part])
    XCTAssertEqual(f.message.answer, "> Площадка открывается в восемь.")
    XCTAssertTrue(f.message.citations.isEmpty)
    let run = try await f.run("Найди «Площадка открывается»", selected: [part])
    try await run.readDocuments()
    XCTAssertEqual(run.references, [part])
    XCTAssertTrue(run.sections.joined().contains("Площадка открывается в восемь."))
  }

  func testBriefHonorsOnlyThePinnedTranscriptLineAndLocalFileParagraph() async throws {
    let f = AgentFixture()
    let line = try XCTUnwrap(AgentLine.manual(f.m.meetings[1]).last?.source)
    let doc = LocalDoc(url: URL(fileURLWithPath: "/test/сроки.md"),
                       text: "Стоимость билета 3500 рублей.\nПлощадка открывается в восемь.",
                       status: "В индексе", managed: true)
    f.m.docs = [doc]
    var part = Attachment(doc)
    part.segmentKey = "text#1"
    try await f.send("Дай сводку по проекту", selected: [line, part], cloud: false)
    XCTAssertNil(f.message.status)
    XCTAssertEqual(f.message.citations.map(\.segmentKey), ["text#1", "text#1"], "Обе ссылки должны вести к выбранным фрагментам")
    XCTAssertEqual(f.message.citations.first?.stamp, "03:09")
    XCTAssertEqual(f.message.citations.last?.localRevision, doc.revision)
    XCTAssertTrue(f.message.answer.contains("Обновлю баннер"))
    XCTAssertTrue(f.message.answer.contains("Площадка открывается в восемь"))
    XCTAssertFalse(f.message.answer.contains("Проверю данные"))
    XCTAssertFalse(f.message.answer.contains("3500"))
    part.segmentKey = "text#10"
    try await f.send("Дай сводку по проекту", selected: [part], cloud: false)
    XCTAssertTrue(f.message.citations.isEmpty)
    XCTAssertFalse(f.message.answer.contains("3500"))
    XCTAssertFalse(f.message.answer.contains("Площадка открывается"))
  }

  func testExplicitParagraphOutranksProjectFactsAndNeverRestoresWithdrawnText() async throws {
    let f = AgentFixture()
    f.connect(corrected: true)
    let passage = WorkspacePassage(id: "p3", location: "Стр. 3", text: "Другая страница")
    try await f.send("Что известно о проекте?", selected: [Attachment(f.doc, passage: passage)], cloud: false)
    XCTAssertNil(f.message.status)
    XCTAssertEqual(f.message.citations.map(\.segmentKey), ["p3"])
    XCTAssertFalse(f.message.answer.contains("Лимит заявок"))
    try await f.send("Что известно о проекте?", selected: [Attachment(f.doc)], cloud: false)
    XCTAssertTrue(f.message.answer.contains("Лимит заявок равен 23"))
    XCTAssertFalse(f.message.answer.contains("Лимит заявок равен 12"))
  }

  func testTwelveSourceBoundaryIsAtomicForACitationPairAndInitialConflict() {
    let links = (1...13).map { Attachment(Minutes(name: "Материал \($0)", text: "Параграф \($0)")) }
    var brief = ProjectBrief()
    for i in 0..<11 { brief.row("Факт", "Содержание", [links[i]]) }
    XCTAssertEqual(brief.refs.count, 11)
    brief.row("Сравнение", "Нужны обе ссылки", [links[11], links[12]])
    XCTAssertEqual(brief.lines.count, 11)
    XCTAssertEqual(brief.refs, Array(links.prefix(11)), "Пара ссылок не должна выходить за общий лимит")
    XCTAssertTrue(brief.limited)
    brief.row("Последний", "Совпадающая и новая ссылка", [links[0], links[11]])
    XCTAssertEqual(brief.refs, Array(links.prefix(12)))
    XCTAssertTrue(brief.lines.last?.hasSuffix("[1] [12]") == true)

    var initial = ProjectBrief()
    initial.include(.init(text: "Два разных решения", sources: links))
    XCTAssertTrue(initial.lines.isEmpty)
    XCTAssertTrue(initial.refs.isEmpty)
    XCTAssertTrue(initial.limited)
  }

  func testLongContextIsBoundedAndCitationsComeFromCurrentUserSelection() async throws {
    let f = AgentFixture()
    f.m.about = String(repeating:"очень длинная строка ", count: 5000)
    let minutes = (0..<12).map { i in
      Minutes(name: "Встреча \(i)", text: "Женя — Поставка \(i). " + String(repeating:"слово ", count: 1000))
    }
    f.m.meetings = minutes
    try await f.send("Обзор проекта", cloud: false)
    XCTAssertLessThanOrEqual(f.message.answer.utf8.count, 12288)
    XCTAssertLessThanOrEqual(f.message.citations.count, 12)
    try await f.send("Обзор проекта", selected: minutes.map(Attachment.init), cloud: false)
    XCTAssertNil(f.message.status)
    XCTAssertTrue(f.message.answer.contains("Поставка 0"))
    XCTAssertLessThanOrEqual(f.message.answer.utf8.count, 12288)
    XCTAssertTrue(f.message.citations.allSatisfy { $0.meetingID != nil })
    XCTAssertFalse(f.message.answer.contains("очень длинная"))
  }

  func testPermitRejectsExtraMissingAndReplayedConsent() async throws {
    let f = AgentFixture()
    let run = try await f.run("Покажи открытые задачи проекта")
    for approvals: Set<UUID> in [[], [f.other], [f.other, f.m.uid]] {
      XCTAssertThrowsError(try run.permit.consume(approvals)) {
        XCTAssertEqual($0 as? AgentFailure, .restricted)
      }
    }
    _ = try await run.runCloud(approved: [f.m.uid])
    do {
      _ = try await run.runCloud(approved: [f.m.uid])
      XCTFail("Один и тот же запрос был отправлен повторно")
    } catch { XCTAssertEqual(error as? AgentFailure, .restricted) }
    XCTAssertThrowsError(try run.permit.consume([f.m.uid]), "Разрешение на отправку можно использовать только один раз") {
      XCTAssertEqual($0 as? AgentFailure, .restricted)
    }
    XCTAssertEqual(f.calls, 1)
  }
}
