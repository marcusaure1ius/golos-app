import XCTest
@testable import WorkspaceKit

@MainActor final class RecordingLookupTests: XCTestCase {
  private func submit(_ model: Model, text: String = "Где хранится инструмент?") async throws -> Conversation.Exchange {
    model.threads[0].draft = text
    model.send(using: .local)
    if let id = model.responding { await model.answerTasks[id]?.value }
    return try XCTUnwrap(model.threads[0].messages.last)
  }

  private func hit(_ id: String, time: Double?, text: String, owner: UUID? = nil) -> WorkspaceMatch {
    .init(source: .recording(id: id, start: time), passage: .init(id: "quote", location: "01:08", text: text),
          semantic: false, ownerID: owner)
  }

  func testResolveInOriginalOrderRejectsAmbiguousOrCrossProjectHits() async throws {
    let a = Model.empty(name: "Север"), b = Model.empty(name: "Юг")
    let db = Library(location: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    db.url = nil
    db.projects = [a, b]
    let call = WorkspaceRecording(id: "shared", name: "Обсуждение", date: .now)
    var reads = [UUID: Int]()
    for m in db.projects {
      m.linked = true
      db.wire(m)
      m.recordingSource = .init(list: { _ in [call] }, transcript: { owner, _ in
        reads[owner, default: 0] += 1
        return [
          WorkspaceLine(time: "01:08", speaker: "Я", text: "Секция семь.", key: "68.0#0"),
          WorkspaceLine(time: "01:08", speaker: "Участник", text: "Секция семь. Можно входить.", key: "68.0#1"),
          WorkspaceLine(time: "01:10", speaker: "Я", text: "Секция семь.", key: "70.0#2")
        ]
      })
    }
    let entries = [
      hit("shared", time: 68, text: "Секция семь.", owner: b.uid),
      hit("shared", time: 68, text: "Секция", owner: a.uid),
      hit("shared", time: 67.99999, text: "Можно входить.", owner: a.uid),
      hit("shared", time: nil, text: "Секция семь.", owner: a.uid),
      hit("shared", time: 70, text: "Секция семь.", owner: a.uid),
      hit("shared", time: .infinity, text: "Секция семь."),
      hit("missing", time: 68, text: "Секция семь.", owner: a.uid)
    ]
    let scoped = try await a.resolvedMatches(entries, within: [a.uid])
    XCTAssertEqual(reads, [a.uid: 1])
    XCTAssertEqual(scoped.map { $0?.segmentKey }, [nil, nil, "68.0#1", nil, "70.0#2", nil, nil])
    XCTAssertEqual(scoped[2]?.recordingFragment, "quote")
    let all = try await a.resolvedMatches(entries, within: [a.uid, b.uid])
    XCTAssertEqual(reads, [a.uid: 2, b.uid: 1])
    XCTAssertEqual(all[0]?.ownerID, b.uid)
    XCTAssertEqual(all[0]?.segmentKey, "68.0#0")
    XCTAssertNil(all[0]?.recordingFragment)
    XCTAssertEqual(Array(all.dropFirst()), Array(scoped.dropFirst()))
  }

  func testChangedFirstTranscriptWhileSecondReadWaitsInvalidatesTheEarlierLink() async throws {
    let model = Model.empty(name: "Встречи")
    model.linked = true
    let reader = ControlledReader()
    let calls = ["a", "b"].map { WorkspaceRecording(id: $0, name: "Пилот", date: .distantPast) }
    var revisions = ["a": "1", "b": "1"]
    let entries = calls.map { hit($0.id, time: 8, text: "Версия 1.") }
    model.recordingSource = .init(list: { _ in calls }, loadTranscript: { _, id in
      if id == "b" { await reader.read() }
      return [.init(time: "00:08", speaker: "Я", text: "Версия \(revisions[id]!).", key: "8.0#0")]
    }, revision: { _, id in revisions[id] })
    let request = Task { try await model.resolvedMatches(entries, within: [model.uid]) }
    try await reader.waitForRead()
    revisions["a"] = "2"
    await reader.finish()
    let result = try await request.value
    XCTAssertNil(result[0])
    let valid = try XCTUnwrap(result[1])
    XCTAssertTrue(model.canCite([valid]))
    var saved = Conversation.Exchange(question: "Вопрос", answer: "")
    saved.finish(.init(text: "Ответ", sources: [valid]))
    XCTAssertNil(saved.citations.first?.transcriptRevision)
    XCTAssertNotNil(saved.citations.first?.recordingDigest)
    revisions["b"] = "2"
    XCTAssertFalse(model.canCite([valid]))
  }

  func testSameWordsAtSamePositionDoNotTurnAnOldSearchResultIntoANewCitation() async throws {
    let model = Model.empty(name: "Встречи")
    model.linked = true
    let record = WorkspaceRecording(id: "one", name: "Пилот", date: .distantPast)
    let line = WorkspaceLine(time: "00:08", speaker: "Я", text: "Оставили цену.", key: "8.0#0")
    var revision: String? = "original"
    var reads = 0
    model.recordingSource = .init(list: { _ in [record] }, transcript: { _, _ in
      reads += 1
      return [line]
    }, revision: { _, _ in revision })
    let entry = WorkspaceMatch(source: .recording(id: record.id, start: 8),
                               passage: .init(id: "line", location: "00:08", text: line.text),
                               semantic: false, transcriptRevision: "original")
    let before = try await model.resolvedMatches([entry], within: [model.uid])
    XCTAssertNotNil(before[0])
    revision = "replacement"
    XCTAssertNil(model.resolve(entry))
    let changed = try await model.resolvedMatches([entry], within: [model.uid])
    XCTAssertNil(changed[0])
    revision = nil
    let count = reads
    let missing = try await model.resolvedMatches([entry], within: [model.uid])
    XCTAssertNil(missing[0])
    XCTAssertNil(model.resolve(entry))
    XCTAssertEqual(count, reads)
  }

  func testRevocationAndCancellationWhileWaitingForDiskCannotReturnAHit() async throws {
    for cancel in [false, true] {
      let model = Model.empty(name: "Отчёт")
      model.linked = true
      let reader = ControlledReader()
      let call = WorkspaceRecording(id: "test", name: "Проект", date: .now)
      var present = true
      model.recordingSource = .init(list: { _ in present ? [call] : [] }, transcript: { _, _ in
        XCTFail("Повторное синхронное чтение"); return []
      }, loadTranscript: { _, _ in
        await reader.read()
        return [.init(time: "00:08", speaker: "Я", text: "Здесь.", key: "8.0#0")]
      })
      let item = hit(call.id, time: 8, text: "Здесь.")
      let request = Task { try await model.resolvedMatches([item], within: [model.uid]) }
      try await reader.waitForRead()
      if cancel { request.cancel() } else { present = false }
      await reader.finish()
      do {
        let result = try await request.value
        XCTAssertFalse(cancel)
        XCTAssertEqual(result, [nil])
      } catch is CancellationError { XCTAssertTrue(cancel) }
    }
  }

  func testLatestAndAttachedMeetingUseCancelableReadAndNeverSurfaceLateQuotes() async throws {
    for attached in [false, true] {
      let model = Model.empty(name: "Отмена")
      model.linked = true
      let reader = ControlledReader()
      let record = WorkspaceRecording(id: "pilot", name: "Пилот", date: .now)
      let lines = [WorkspaceLine(time: "01:12", speaker: "Б", text: "Решили закупить проектор.", key: "72.0#0")]
      model.recordingSource = .init(list: { _ in [record] }, transcript: { _, _ in
        XCTFail("Нельзя читать запись синхронно в потоке окна")
        return lines
      }, loadTranscript: { _, _ in await reader.read(); return lines })
      if attached { model.attach(Attachment(record)) }
      model.threads[0].draft = attached ? "Что решили?" : "Что решили на последней встрече?"
      model.send(using: .local)
      let id = try XCTUnwrap(model.responding)
      let task = try XCTUnwrap(model.answerTasks[id])
      try await reader.waitForRead()
      model.threads[0].draft = "Следующий вопрос"
      model.stopReply(id)
      await reader.finish()
      await task.value
      let result = try XCTUnwrap(model.threads[0].messages.last)
      XCTAssertEqual(result.status, .stopped)
      XCTAssertTrue(result.citations.isEmpty)
      XCTAssertFalse(result.answer.contains("проектор"))
      XCTAssertEqual(model.threads[0].draft, "Следующий вопрос")
    }
  }

  func testSeparateDecisionAfterAnExplicitDiscussionIsContextNotProof() async throws {
    let call = WorkspaceRecording(id: "pilot", name: "Проверка поставки", date: .now)
    let topic = WorkspaceLine(time: "00:08", speaker: "Участники", text: "Обсудили варианты поставки.", key: "8.0#0")
    let resolution = WorkspaceLine(time: "01:08", speaker: "Я", text: "Решили отправить образец в среду.", key: "68.0#1")
    let other = WorkspaceLine(time: "01:44", speaker: "Я", text: "Мария подготовит документы к пятнице.", key: "104.0#2")
    func ask(_ rows: [WorkspaceLine], _ text: String = "Что решили по поставке?",
             title: String? = nil, in workspace: Model? = nil) async throws -> Conversation.Exchange {
      let model = workspace ?? Model.empty(name: "Атлас")
      let source = WorkspaceRecording(id: call.id, name: title ?? call.name, date: .now)
      model.recordingSource = .init(list: { _ in [source] }, transcript: { _, _ in rows })
      model.attach(Attachment(source))
      return try await submit(model, text: text)
    }
    let workspace = Model.empty(name: "Атлас")
    let answer = try await ask([topic, resolution, other], in: workspace)
    XCTAssertEqual(answer.citations.compactMap(\.segmentKey), ["8.0#0", "68.0#1"], answer.answer)
    XCTAssertTrue(answer.answer.contains("Обсудили варианты поставки."))
    XCTAssertTrue(answer.answer.contains("Решили отправить образец в среду."))
    XCTAssertTrue(answer.answer.contains("Следующая реплика"))
    XCTAssertFalse(answer.answer.contains("Мария"))
    XCTAssertTrue(answer.answer.contains("не подтверждена"))
    workspace.propose(answer.answer, answer.citations + answer.files, origin: answer.id)
    let draft = workspace.taskDraft
    XCTAssertEqual(draft.title, "Уточнить решение по поставке")
    XCTAssertEqual(draft.note, """
      Связь решения с темой прямо не подтверждена. Проверь обе реплики.

      Обсуждение
      Участники — Обсудили варианты поставки.

      Следующая реплика
      Я — Решили отправить образец в среду.
      """)
    XCTAssertEqual(workspace.threads[workspace.current].messages.last?.answer, answer.answer)
    XCTAssertTrue(answer.answer.contains("**Обсуждение**"))
    XCTAssertEqual(draft.links.compactMap(\.segmentKey), ["8.0#0", "68.0#1"])
    XCTAssertEqual(draft.due, TaskDeadline.none)
    XCTAssertNil(draft.offer)
    XCTAssertTrue(workspace.work.isEmpty)
    let far = WorkspaceLine(time: "30:00", speaker: "Я", text: resolution.text, key: "1800.0#1")
    let no = try await [
      ask([topic, other, resolution]), ask([topic, far]), ask([resolution]),
      ask([topic, resolution], title: "Разное"),
      ask([topic, resolution], "Что решили по поставке оборудования?"),
      ask([topic, resolution], "Найди «варианты поставки»"),
      ask([topic, resolution], "Когда будет поставка?")
    ]
    for exchange in no {
      XCTAssertFalse(exchange.citations.contains { $0.segmentKey == resolution.key || $0.segmentKey == far.key }, exchange.question)
      XCTAssertFalse(exchange.answer.contains("в среду"), exchange.question)
    }
    let direct = WorkspaceLine(time: "02:10", speaker: "А", text: "Поставку решили отложить.", key: "130.0#3")
    let confirmed = try await ask([topic, resolution, other, direct])
    XCTAssertEqual(confirmed.citations.compactMap(\.segmentKey), ["130.0#3"])
  }

  func testTitleMatchAloneIsNotAnAnswerToADecisionQuestion() async throws {
    let model = Model.empty(name: "Открытие")
    let record = WorkspaceRecording(id: "pilot", name: "Поставки", date: .now)
    var reads = 0
    model.recordingSource = .init(list: { _ in [record] }, loadTranscript: { _, _ in
      reads += 1
      return [.init(time: "00:11", speaker: "А", text: "Решили перенести поставки на вторник.", key: "11#0")]
    })
    let answer = try await submit(model, text: "Что решили на встрече про поставки?")
    XCTAssertTrue(answer.answer.contains("вторник"), answer.answer)
    XCTAssertEqual(answer.citations.first?.segmentKey, "11#0")
    XCTAssertEqual(reads, 1)
  }

  func testOneUnreadableTranscriptDoesNotHideADecisionOrRedirectALatestRequest() async throws {
    for explicitError in [false, true] {
      let model = Model.empty(name: "Обсуждения")
      let bad = WorkspaceRecording(id: "bad", name: "План", date: .now)
      let good = WorkspaceRecording(id: "good", name: "Поставки", date: .distantPast)
      var reads = [String]()
      model.recordingSource = .init(list: { _ in [good, bad] }, loadTranscript: { _, key in
        reads.append(key)
        if key == "bad" {
          if explicitError { throw CocoaError(.fileReadCorruptFile) }
          return []
        }
        return [.init(time: "00:11", speaker: "А", text: "Решили перенести поставки на вторник.", key: "11#0")]
      })
      let found = try await submit(model, text: "Что решили на встрече про поставки?")
      XCTAssertEqual(reads, ["bad", "good"])
      XCTAssertEqual(found.citations.first?.recordingID, good.id)
      XCTAssertTrue(found.answer.contains("вторник"))
      XCTAssertTrue(found.detail?.contains("недоступна") == true)
      for explicit in [false, true] {
        reads = []
        if explicit { model.attach(Attachment(bad)) }
        let missing = try await submit(model, text: explicit ? "Что решили?" : "Что решили на последней встрече?")
        XCTAssertEqual(reads, ["bad"])
        XCTAssertEqual(missing.status, .failed)
        XCTAssertTrue(missing.citations.isEmpty)
        XCTAssertFalse(missing.answer.contains("вторник"))
      }
    }
  }

  func testLatestAnswerFailsClosedIfTheTranscriptChangesBeforeItIsRead() async throws {
    let model = Model.empty(name: "Встречи")
    model.linked = true
    let record = WorkspaceRecording(id: "pilot", name: "Пилот", date: .now)
    var revision = "was"
    model.recordingSource = .init(list: { _ in [record] }, loadTranscript: { _, _ in
      revision = "replaced"
      return [.init(time: "00:11", speaker: "А", text: "Решили перенести поставки на вторник.", key: "11#0")]
    }, revision: { _, _ in revision })
    let answer = try await submit(model, text: "Что решили на последней встрече?")
    XCTAssertEqual(answer.status, .failed)
    XCTAssertTrue(answer.citations.isEmpty)
    XCTAssertFalse(answer.answer.contains("вторник"))
  }

  func testSearchReadsEachTranscriptOncePerRequestAndRechecksContentNextTime() async throws {
    let model = Model.empty(name: "Мастерская")
    model.linked = true
    let calls = ["a", "b"].map { WorkspaceRecording(id: $0, name: "Инвентарь", date: .now) }
    let rows = (0..<4096).map { i in
      WorkspaceLine(time: "00:00", speaker: "Я", text: "Инструмент хранится в секции \(i).", key: "\(i).0#\(i)")
    }
    var reads = [String: Int]()
    var replaced = false
    model.recordingSource = .init(list: { _ in calls }, transcript: { _, id in
      reads[id, default: 0] += 1
      return replaced ? [] : rows
    }, player: { _, _ in XCTFail("Поиск не должен открывать аудио"); return nil })
    let hits = (0..<20).map { i in
      WorkspaceMatch(source: .recording(id: calls[i % 2].id, start: Double(4000 + i)),
                     passage: .init(id: "\(i)", location: "Час спустя", text: rows[4000 + i].text),
                     semantic: false, ownerID: model.uid)
    }
    model.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: hits) },
                            extract: { _ in [] }, enqueue: { _, _ in })
    let first = try await submit(model)
    XCTAssertEqual(reads, ["a": 1, "b": 1])
    XCTAssertEqual(first.citations.first?.recordingID, "a")
    XCTAssertEqual(first.citations.first?.segmentKey, "4000.0#4000")
    XCTAssertTrue(first.answer.contains("секции 4000"), first.answer)
    replaced = true
    let second = try await submit(model)
    XCTAssertEqual(reads, ["a": 2, "b": 2])
    XCTAssertTrue(second.citations.isEmpty)
    XCTAssertFalse(second.answer.contains("секции 4000"))
  }
}
