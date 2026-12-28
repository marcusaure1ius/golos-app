import XCTest
@testable import WorkspaceKit

private actor AccessLog {
  var calls = [String]()
  func record(_ operation: String) { calls.append(operation) }
}

/// Deliberately ignores cancellation to simulate a late external reader.
actor ControlledReader {
  private var entered = false
  private var signalled: [CheckedContinuation<Void, Error>] = []
  private var suspended: CheckedContinuation<Void, Never>?
  func read() async {
    await withCheckedContinuation { continuation in
      suspended = continuation
      entered = true
      signalled.forEach { $0.resume() }
      signalled.removeAll()
    }
  }
  func waitForRead() async throws {
    guard !entered else { return }
    let timeout = Task {
      try await Task.sleep(for: .seconds(3))
      signalled.forEach { $0.resume(throwing: TestError.readerNeverStarted) }
      signalled.removeAll()
    }
    defer { timeout.cancel() }
    try await withCheckedThrowingContinuation { signalled.append($0) }
  }
  private enum TestError: Error { case readerNeverStarted }
  func finish() {
    suspended?.resume()
    suspended = nil
  }
}

@MainActor final class AssistantTests: XCTestCase {
  private let row = WorkspaceDocument(id: UUID(), version: UUID(), title: "Тарифы", filename: "тариф.csv")
  private let a = WorkspacePassage(id: "K1", location: "Абзац 4", text: "Стоимость тарифа Сирень составляет 4275 рублей.")
  private let b = WorkspacePassage(id: "K2", location: "Абзац 7", text: "Отменили сбор за выпуск карты.")

  private func model(_ log: AccessLog, delay: Bool = false, reader: ControlledReader? = nil) -> Model {
    let item = Model.empty(name: "Команда")
    let owner = item.uid
    let (doc, first, second) = (row, a, b)
    item.linked = true
    item.availableDocuments = [doc]
    item.knowledge = WorkspaceKnowledge(read: { project, file in
      guard project == owner, file.version == doc.version else { throw LocalReadError.sourceUnavailable }
      await log.record("selected")
      return [second, first]
    }, lookup: { project, _ in
      guard project == owner else { throw LocalReadError.sourceUnavailable }
      await log.record("search")
      if let reader { await reader.read() }
      if delay { try? await Task.sleep(for: .milliseconds(100)) }
      return WorkspaceMatches(entries: [.init(source: .document(doc), passage: first, semantic: false)])
    }, extract: { _ in
      await log.record("temporary")
      return [.init(id: "tmp", location: "1", text: "На листе дежурств код 6930.")]
    }, enqueue: { _, files in await log.record(files.map(\.lastPathComponent).joined(separator: ",")) })
    return item
  }

  @discardableResult private func ask(_ m: Model, _ text: String) async throws -> Conversation.Exchange {
    let target = m.current
    m.threads[target].draft = text
    m.send()
    if let job = m.responding { await m.answerTasks[job]?.value }
    return try XCTUnwrap(m.threads[target].messages.last)
  }

  func testAttachedVersionIsReadAndCitedAtThePassageWithoutSearchingOtherSources() async throws {
    let log = AccessLog()
    let m = model(log)
    m.scope = "Только задачи"
    m.attach(Attachment(row))
    let answer = try await ask(m, "Сколько стоит Сирень?")
    XCTAssertTrue(answer.answer.contains("4275"))
    XCTAssertFalse(answer.answer.contains("карты"))
    XCTAssertEqual(answer.files, [Attachment(row)])
    XCTAssertEqual(answer.citations.first?.document, row)
    XCTAssertEqual(answer.citations.first?.segmentKey, "K1")
    XCTAssertNil(answer.status)
    let access = await log.calls
    XCTAssertEqual(access, ["selected"])
    m.view(try XCTUnwrap(answer.citations.first))
    XCTAssertEqual(m.pane, .file)
    XCTAssertEqual(m.readingDocument?.segmentKey, "K1")
    m.availableDocuments = []
    m.attach(Attachment(row))
    let revoked = try await ask(m, "Сирень")
    XCTAssertEqual(revoked.status, .failed)
    XCTAssertFalse(revoked.answer.contains("4275"))
    XCTAssertTrue(revoked.citations.isEmpty)
  }

  func testTemporaryPhotoUsesOnlyExtractorAndNeverBecomesProjectContent() async throws {
    let log = AccessLog()
    let m = model(log)
    let file = Attachment(URL(fileURLWithPath: "/test/скан.png"))
    m.attach(file)
    let answer = try await ask(m, "Какой код на листе?")
    XCTAssertTrue(answer.answer.contains("6930"))
    XCTAssertTrue(answer.citations.isEmpty)
    XCTAssertEqual(answer.files, [file])
    XCTAssertTrue(m.docs.isEmpty)
    let next = try await ask(m, "А какой код на листе?")
    XCTAssertFalse(next.answer.contains("6930"))
    let access = await log.calls
    XCTAssertEqual(access, ["temporary", "search"])
  }

  func testQueryMatchesContentAndScopeChangesNeverUseUnselectedMaterial() async throws {
    let log = AccessLog()
    let m = model(log)
    let reply = try await ask(m, "Какова стоимость тарифа «Сирень»?")
    XCTAssertTrue(reply.answer.contains("4275"))
    XCTAssertEqual(reply.citations.first?.document?.id, row.id)
    let unrelated = try await ask(m, "Какой у нас «фиолетовый» тариф?")
    XCTAssertFalse(unrelated.answer.contains("4275"))
    XCTAssertTrue(unrelated.citations.isEmpty)
    m.scope = "Только задачи"
    let tasks = try await ask(m, "Сколько стоит Сирень?")
    XCTAssertFalse(tasks.answer.contains("4275"))
    let access = await log.calls
    XCTAssertEqual(access, ["search", "search"])
  }

  func testReplyIsBoundToStableMessageAcrossChatDeletionSwitchStopAndRelaunch() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let log = AccessLog()
    let m = model(log, delay: true)
    let db = Library(location: file)
    db.projects = [m]
    m.threads[0].title = "Другой"
    m.newChat()
    m.threads[1].draft = "Сирень"
    m.send()
    let initial = try XCTUnwrap(m.responding)
    let job = m.answerTasks[initial]
    m.eraseChat(0)
    m.newChat()
    m.threads[1].draft = "Сирень 2"
    m.send()
    let second = try XCTUnwrap(m.responding)
    db.persist()
    let copy = Library(location: file)
    XCTAssertEqual(copy.m.threads[1].messages[0].status, .stopped)
    m.stopReply(second)
    m.restoreQuestion(second)
    await job?.value
    XCTAssertEqual(m.threads[0].messages.first?.id, initial)
    XCTAssertTrue(m.threads[0].messages.first?.answer.contains("4275") == true)
    XCTAssertEqual(m.threads[1].messages[0].status, .stopped)
    XCTAssertFalse(m.threads[1].messages[0].answer.contains("4275"))
    XCTAssertEqual(m.threads[1].draft, "Сирень 2")
    XCTAssertTrue(m.answerTasks.isEmpty)
  }

  func testNoLateAnswerAfterRemovingOwnerAndNoStaleCommit() async throws {
    let m = model(AccessLog(), delay: true)
    m.threads[0].draft = "Сирень"
    m.send()
    let id = try XCTUnwrap(m.responding)
    m.availableDocuments = []
    await m.answerTasks[id]?.value
    XCTAssertFalse(m.threads[0].messages[0].answer.contains("4275"))
    XCTAssertTrue(m.threads[0].messages[0].citations.isEmpty)
    m.threads[0].draft = "Повтор"
    m.send()
    let pending = try XCTUnwrap(m.responding)
    let old = m.answerTasks[pending]
    m.eraseChat(0)
    await old?.value
    XCTAssertTrue(m.threads[0].messages.isEmpty)
  }

  func testRecordedAsAVerbDoesNotSwitchFromDocumentOrTasksToLastMeeting() async throws {
    let m = model(AccessLog())
    let call = WorkspaceRecording(id: "meeting", name: "Итоги", date: .now)
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in
      [.init(time: "00:20", speaker: "Анна", text: "Решили отправить посылку.")]
    })
    m.work = [.init(id: 88, name: "Передать ключи", due: TaskDeadline.string(.now))]
    let document = try await ask(m, "Что записано в последней версии документа?")
    XCTAssertEqual(document.citations.first?.document, row)
    XCTAssertFalse(document.answer.contains("посылку"))
    let tasks = try await ask(m, "Какие задачи записаны на сегодня?")
    XCTAssertTrue(tasks.answer.contains("Передать ключи"))
    XCTAssertEqual(tasks.citations.first?.taskID, 88)
    let last = try await ask(m, "Что решили в последней записи?")
    XCTAssertEqual(last.citations.first?.recordingID, call.id)
    XCTAssertTrue(last.answer.contains("посылку"))
  }

  func testEmptyMemoryFallsBackToRealTranscriptButAnExplicitMemoryQuestionStaysScoped() async throws {
    let m = Model.empty(name: "Берег")
    m.linked = true
    let call = WorkspaceRecording(id: "harbour", name: "Итоги", date: .now)
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [
      .init(time: "01:08", speaker: "Мария", text: "Решили перенести разгрузку на западный причал.", key: "68.0#0")
    ] })
    let log = AccessLog()
    m.knowledge = WorkspaceKnowledge(read: { _, _ in [] }, lookup: { _, _ in
      await log.record("find")
      return .init(entries: [])
    }, extract: { _ in [] }, memory: .init { _ in .init(current: []) }, enqueue: { _, _ in })
    let brief = try await ask(m, "Что решили по проекту?")
    XCTAssertTrue(brief.answer.contains("западный причал"), brief.answer)
    XCTAssertEqual(brief.citations.first?.recordingID, call.id)
    XCTAssertEqual(brief.citations.first?.stamp, "01:08")
    XCTAssertNil(brief.memoryProjectID)
    let explicit = try await ask(m, "Что записано в памяти проекта?")
    XCTAssertTrue(explicit.answer.contains("пока нет записей"), explicit.answer)
    XCTAssertTrue(explicit.citations.isEmpty)
    let calls = await log.calls
    XCTAssertEqual(calls, ["find"])
  }

  func testWithdrawnDecisionCannotReturnThroughFallbackButOriginalMeetingIsStillReadable() async throws {
    let m = Model.empty(name: "Берег")
    m.linked = true
    let call = WorkspaceRecording(id: "harbour", name: "Итоги", date: .now)
    let old = WorkspaceLine(time: "01:08", speaker: "Мария", text: "Решили перенести разгрузку на западный причал.", key: "68.0#0")
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [old] })
    let link = WorkspaceMatch(source: .recording(id: call.id, start: 68),
          passage: .init(id: "h", location: "01:08", text: old.text), semantic: false, ownerID: m.uid)
    m.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: [link]) },
      extract: { _ in [] }, memory: .init { _ in
        .init(current: [], withdrawn: [.recording(id: "harbour", start: 68, digest: WorkspaceMemory.lineDigest(old.text))])
      }, enqueue: { _, _ in })
    let brief = try await ask(m, "Что решили по проекту?")
    XCTAssertFalse(brief.answer.contains("западный причал"), brief.answer)
    XCTAssertTrue(brief.citations.isEmpty, brief.answer)
    XCTAssertTrue(brief.answer.contains("отмен") || brief.detail?.contains("отмен") == true)
    let simple = try await ask(m, "Что решили?")
    XCTAssertFalse(simple.answer.contains("западный причал"), simple.answer)
    let original = try await ask(m, "Что решили на последней встрече?")
    XCTAssertTrue(original.answer.contains("западный причал"), original.answer)
    XCTAssertEqual(original.citations.first?.stamp, "01:08")
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [
      old, .init(time: "01:08", speaker: "Ольга", text: "Решили перенести разгрузку на восточный причал.", key: "68.0#1")
    ] })
    let next = try await ask(m, "Что решили по проекту?")
    XCTAssertTrue(next.answer.contains("восточный причал"), next.answer)
    XCTAssertFalse(next.answer.contains("западный причал"))
    XCTAssertEqual(next.citations.first?.stamp, "01:08")
    XCTAssertEqual(next.citations.first?.segmentKey, "68.0#1")
  }

  func testOldTopicAfterManualCorrectionDoesNotRestoreOriginalQuote() async throws {
    let m = Model.empty(name: "Берег")
    m.linked = true
    let call = WorkspaceRecording(id: "port", name: "Протокол", date: .now)
    let original = WorkspaceLine(time: "01:08", speaker: "Мария", text: "Решили использовать западный причал.", key: "68.0#0")
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [original] })
    let link = WorkspaceMatch(source: .recording(id: call.id, start: 68),
          passage: .init(id: "h", location: "01:08", text: original.text), semantic: false, ownerID: m.uid)
    m.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: [link]) },
      extract: { _ in [] }, memory: .init { _ in
        .init(current: [.init(kind: .decision, text: "Выбран восточный причал.", sources: [link], manual: true)],
              withdrawn: [.recording(id: "port", start: 68, digest: WorkspaceMemory.lineDigest(original.text))])
      }, enqueue: { _, _ in })
    let old = try await ask(m, "Что решили про западный причал?")
    XCTAssertFalse(old.answer.contains("использовать западный"), old.answer)
    XCTAssertTrue(old.citations.isEmpty)
    let updated = try await ask(m, "Что решили про восточный причал?")
    XCTAssertTrue(updated.answer.contains("Выбран восточный"), updated.answer)
    XCTAssertEqual(updated.citations.first?.segmentKey, "68.0#0")
  }

  func testUnavailableMemoryDoesNotPromoteUncheckedClaimsToCurrentDecisions() async throws {
    let m = Model.empty(name: "Берег")
    m.linked = true
    let call = WorkspaceRecording(id: "harbour", name: "Итоги", date: .now)
    m.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [
      .init(time: "01:08", speaker: "Мария", text: "Решили отменить рейс.", key: "68.0#0")
    ] })
    for state in [WorkspaceMemory.Snapshot(current: [], omitted: true),
                  .init(current: [], limited: true), nil] {
      m.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
        extract: { _ in [] }, memory: .init { _ in
          guard let state else { throw LocalReadError.sourceUnavailable }
          return state
        }, enqueue: { _, _ in })
      let brief = try await ask(m, "Что решили по проекту?")
      XCTAssertFalse(brief.answer.contains("отменить рейс"))
      XCTAssertTrue(brief.citations.isEmpty)
      XCTAssertEqual(brief.memoryProjectID, m.uid)
    }
  }

  func testMemoryTopicAndKindAreMatchedBeforeLimitingTheAnswer() async throws {
    let m = Model.empty(name: "Запуск")
    m.linked = true
    let (project, doc, fragment) = (m.uid, row, a)
    m.availableDocuments = [doc]
    m.knowledge = WorkspaceKnowledge(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
      extract: { _ in [] }, memory: .init { _ in
        let proof = WorkspaceMatch(source: .document(doc), passage: fragment, semantic: false, ownerID: project)
        var facts = (1...8).map { i in
          WorkspaceMemory.Fact(kind: .decision, text: "Проверить настройку \(i)", sources: [proof],
                               manual: false, qualifications: ["Среда — staging"])
        }
        facts.append(.init(kind: .decision, text: "Включить выгрузку", sources: [proof], manual: true,
                           qualifications: ["Среда — production"]))
        facts.append(.init(kind: .deadline, text: "Выпуск 14 марта", sources: [proof], manual: true))
        facts.append(.init(kind: .openQuestion, text: "Нужны ли резервы?", sources: [proof], manual: true))
        return .init(current: facts)
      }, enqueue: { _, _ in })
    let live = try await ask(m, "Что решили по проекту для production?")
    XCTAssertTrue(live.answer.contains("Включить выгрузку"), live.answer)
    XCTAssertEqual(live.memoryProjectID, m.uid)
    let copy = try JSONDecoder().decode(Conversation.Exchange.self, from: JSONEncoder().encode(live))
    XCTAssertEqual(copy.memoryProjectID, m.uid)
    XCTAssertFalse(live.answer.contains("staging"))
    let date = try await ask(m, "Какие сроки в памяти проекта?")
    XCTAssertTrue(date.answer.contains("14 марта"), date.answer)
    XCTAssertFalse(date.answer.contains("Проверить настройку"))
    let questions = try await ask(m, "Какие открытые вопросы проекта?")
    XCTAssertTrue(questions.answer.contains("Нужны ли резервы?"), questions.answer)
    XCTAssertFalse(questions.answer.contains("14 марта"))
    let missing = try await ask(m, "Что в памяти проекта про конвейер?")
    XCTAssertTrue(missing.citations.isEmpty, missing.answer)
  }

  func testOverviewOnlyUsesCurrentProjectEvidenceAndNeverOverridesAnExplicitSelection() async throws {
    let m = Model.empty(name: "Атлас")
    m.linked = true
    let (current, doc, part) = (m.uid, row, a)
    m.availableDocuments = [doc]
    let other = UUID()
    let invalid = WorkspaceDocument(id: doc.id, version: UUID(), title: doc.title, filename: doc.filename)
    let memory = WorkspaceMemory { owner in
      XCTAssertEqual(owner, current)
      @Sendable func fact(_ text: String, _ document: WorkspaceDocument, _ id: UUID) -> WorkspaceMemory.Fact {
        .init(kind: .decision, text: text, sources: [
          .init(source: .document(document), passage: part, semantic: false, ownerID: id)
        ], manual: false, qualifications: ["при наличии сертификата", "условия [важны]"])
      }
      return .init(current: [fact("Проверено", doc, current), fact("Чужое", doc, other), fact("Устарело", invalid, current)])
    }
    m.knowledge = WorkspaceKnowledge(read: { _, _ in [part] }, lookup: { _, _ in XCTFail(); return .init(entries: []) },
        extract: { _ in XCTFail(); return [] }, memory: memory, enqueue: { _, _ in XCTFail() })
    let result = try await ask(m, "Что мы решили по проекту?")
    XCTAssertTrue(result.answer.contains("Проверено"))
    XCTAssertTrue(result.answer.contains("при наличии сертификата"))
    XCTAssertTrue(result.answer.contains(#"условия \[важны\]"#))
    XCTAssertFalse(result.answer.contains("[1]"))
    XCTAssertFalse(result.answer.contains("Чужое"))
    XCTAssertFalse(result.answer.contains("Устарело"))
    XCTAssertEqual(result.citations.count, 1)
    XCTAssertEqual(result.citations.first?.segmentKey, part.id)
    XCTAssertNotNil(result.detail)
    m.attach(Attachment(doc))
    let selected = try await ask(m, "Что известно о проекте?")
    XCTAssertFalse(selected.answer.contains("Проверено"))
    m.scope = "Только задачи"
    let tasks = try await ask(m, "Что известно о проекте?")
    XCTAssertFalse(tasks.answer.contains("Проверено"))
  }

  func testExplicitLatestMeetingReplacesFollowUpContext() async throws {
    let m = model(AccessLog())
    let old = WorkspaceRecording(id: "A", name: "План", date: .distantPast)
    let recent = WorkspaceRecording(id: "B", name: "Смета", date: .now)
    m.recordingSource = WorkspaceRecordings(list: { _ in [old, recent] }, transcript: { _, key in
      [.init(time: "00:08", speaker: "Михаил", text: "Решили увеличить бюджет на \(key == "A" ? 10 : 37) процентов")]
    })
    m.attach(Attachment(old))
    let first = try await ask(m, "Что решили?")
    XCTAssertEqual(first.citations.first?.recordingID, old.id)
    let next = try await ask(m, "А что решили на последней встрече про бюджет?")
    XCTAssertTrue(next.answer.contains("37 процентов"))
    XCTAssertEqual(next.citations.first?.recordingID, recent.id)
    XCTAssertFalse(next.answer.contains("10 процентов"))
  }

  func testDistinctSelectionsSurviveEqualTitlesEvenWithIdenticalBodies() async throws {
    for identical in [true, false] {
      let m = model(AccessLog())
      let list = ["one", "two"].map { WorkspaceRecording(id: $0, name: "План", date: .now) }
      m.recordingSource = WorkspaceRecordings(list: { _ in list }, transcript: { _, key in
        [.init(time: "00:12", speaker: "А", text: "Бюджет вырос на \(identical || key == "one" ? 10 : 45) процентов")]
      })
      for event in list { m.attach(.init(event)) }
      let exchange = try await ask(m, "Бюджет")
      XCTAssertEqual(Set(exchange.citations.compactMap(\.recordingID)), ["one", "two"])
      XCTAssertNil(exchange.detail)
      if !identical { XCTAssertTrue(exchange.answer.contains("45 процентов")) }
    }
  }

  func testResumeAfterRevocationReplacementAndStopCannotCommitAnOldAnswer() async throws {
    for variant in ["exclude", "replace", "stop", "unlink"] {
      let controller = ControlledReader()
      let m = model(AccessLog(), reader: controller)
      let url = URL(fileURLWithPath: "/test/folder/index.txt")
      m.docs = [LocalDoc(url: url, text: "Сирень из индекса 4199", status: "Готово")]
      let chosen = Attachment(m.docs[0])
      m.threads[0].draft = variant == "unlink" ? "Сирень" : "Сирень из индекса"
      m.send()
      let id = try XCTUnwrap(m.responding)
      let job = try XCTUnwrap(m.answerTasks[id])
      try await controller.waitForRead()
      switch variant {
      case "exclude": m.exclude(url)
      case "replace": m.docs[0].text = "Другая версия"
      case "stop": m.stopReply(id)
      default: m.availableDocuments = []
      }
      await controller.finish()
      await job.value
      let exchange = try XCTUnwrap(m.threads.first?.messages.last)
      XCTAssertFalse(exchange.answer.contains("4275"), variant)
      if variant == "unlink" {
        // An independent, still-authorized folder also matches. Only it may survive.
        XCTAssertTrue(exchange.answer.contains("4199"))
        XCTAssertEqual(exchange.citations.map(\.url), [url])
        XCTAssertNotNil(exchange.detail)
        continue
      }
      XCTAssertFalse(exchange.answer.contains("4199"), variant)
      XCTAssertTrue(exchange.citations.isEmpty, variant)
      XCTAssertEqual(exchange.status, variant == "stop" ? .stopped : .failed, variant)
      if variant == "exclude" || variant == "replace" {
        m.attach(chosen)
        let retry = try await ask(m, "Какой код на листе?")
        XCTAssertEqual(retry.status, .failed)
        XCTAssertFalse(retry.answer.contains("6930"))
        m.view(chosen)
        XCTAssertNil(m.preview)
        XCTAssertFalse(m.warning.isEmpty)
      }
    }
  }

  func testLongSelectionsCannotCrowdOutOtherAttachments() async throws {
    let m = model(AccessLog())
    let list = ["one", "two", "three"].map { WorkspaceRecording(id: $0, name: "План", date: .now) }
    m.recordingSource = WorkspaceRecordings(list: { _ in list }, transcript: { _, key in
      (1...150).map { n in
        WorkspaceLine(time: "00:\(n)", speaker: "А", text: "Тема \(key) раздел \(n)", key: "key-\(n)")
      }
    })
    for event in list { m.attach(.init(event)) }
    let reply = try await ask(m, "Кратко")
    XCTAssertEqual(Set(reply.citations.compactMap(\.recordingID)), ["one", "two", "three"])
    XCTAssertNil(reply.detail)
  }

  func testCSVLookupDoesNotSelectColumnNameOrStrongerGenericPriceOverRowKey() {
    for label in ["Тариф Сирень,4275 рублей,15 марта", "Сирень,4275,15 марта"] {
      let item = Evidence(link: Attachment(row), title: "Тарифы",
                          text: "Тариф,Стоимость,Дата\n\(label)\nКлевер,3800,20 апреля")
      let result = LocalAnswerEngine.rank(.init("Сколько стоит тариф Клевер?"), items: [item], limit: 3)
      XCTAssertEqual(result.first?.body, "Клевер,3800,20 апреля")
      XCTAssertTrue(LocalAnswerEngine.rank(.init("Сколько стоит тариф Ромашка?"), items: [item], limit: 3).isEmpty)
    }
  }

  func testFocusSingleFactInsideAChunkWithoutUnrelatedRowsOrSentences() {
    let csv = "Тариф,Стоимость,Дата\nСирень,4275 рублей,15 марта\nКлевер,3800 рублей,20 апреля"
    let input = [Evidence(link: Attachment(row), title: "Тарифы", text: csv)]
    let focused = LocalAnswerEngine.rank(LocalQuestion("Сколько стоит тариф Сирень?"), items: input, limit: 3)
    XCTAssertEqual(focused.first?.body, "Сирень,4275 рублей,15 марта")
    let launch = "Проект Лаванда\nОтветственный за пилот — Олег. Согласовали запуск 19 мая.\nКод для стенда — 6397."
    let other = [Evidence(link: .init(.meeting), title: "Обсуждение", text: launch)]
    let hits = LocalAnswerEngine.rank(LocalQuestion("Когда согласовали запуск?"), items: other, limit: 3)
    XCTAssertEqual(hits.first?.body, "Согласовали запуск 19 мая.")
  }

  func testBothFolderAndManualCitationsLeadToTheRightTextBeyondPreviewLimit() async throws {
    let m = Model.empty(name: "Команда")
    let body = String(repeating: "Вводная часть. ", count: 1001) + " Согласовали Ландыш." + String(repeating: "\nПродолжение.", count: 60)
    let file = URL(fileURLWithPath: "/test/material.txt")
    let doc = LocalDoc(url: file, text: body, status: "В индексе")
    let manual = Minutes(name: "Планёрка", text: body)
    m.docs = [doc]
    m.meetings = [manual]
    for attachment in [Attachment(doc), Attachment(manual)] {
      m.attach(attachment)
      let reply = try await ask(m, "Ландыш")
      let citation = try XCTUnwrap(reply.citations.first)
      m.view(citation)
      let key = citation.meetingID != nil ? m.segmentKey : m.previewLink?.segmentKey
      let layout = PassageLayout(body, key: key)
      let index = try XCTUnwrap(layout.selected)
      XCTAssertGreaterThan(index, 1)
      XCTAssertTrue(layout.blocks[index].text.contains("Ландыш"))
      XCTAssertEqual(layout.blocks.map(\.text).joined(), body)
    }
  }

  func testExplicitTaskCreationOnlyProposesAndTaskCodeIsExact() async throws {
    let m = model(AccessLog())
    m.work = [Work(id: 12, name: "Опубликовать план", stage: .done, prefix: "T"),
              Work(id: 1, name: "Сверить показатели", prefix: "T")]
    let result = try await ask(m, "Создай задачу: Согласовать бюджет")
    XCTAssertEqual(result.proposedTitle, "Согласовать бюджет")
    XCTAssertEqual(m.work.count, 2)
    let open = try await ask(m, "Какие задачи открыты?")
    XCTAssertTrue(open.answer.contains("Сверить"))
    XCTAssertFalse(open.answer.contains("Опубликовать"))
    let done = try await ask(m, "Статус T-12?")
    XCTAssertEqual(done.citations.first?.taskID, 12)
    XCTAssertFalse(done.answer.contains("Сверить"))
  }

  func testFolderAndNewDocumentDispatchedSeparatelyInOneDrop() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("one.txt")
    try "Новая версия".write(to: file, atomically: true, encoding: .utf8)
    let log = AccessLog()
    let m = model(log)
    m.docs = [LocalDoc(url: file, text: "Старая", status: "Готово", managed: true)]
    m.receive([file, dir.appendingPathComponent("two.docx")], index: true)
    for _ in 0..<100 where m.importing { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(m.docs.first?.text, "Новая версия")
    let access = await log.calls
    XCTAssertEqual(access, ["two.docx"])
  }

  func testExplicitSnapshotOfWatchedFileDoesNotReplaceLiveSource() async throws {
    let log = AccessLog()
    let m = model(log)
    let file = URL(fileURLWithPath: "/test/watch/Регламент.txt")
    let live = LocalDoc(url: file, text: "Текущая версия", status: "В индексе", managed: true)
    m.docs = [live]
    m.receive([file], index: true, importSnapshot: true)
    for _ in 0..<100 where m.importing { try await Task.sleep(for: .milliseconds(10)) }
    let access = await log.calls
    XCTAssertEqual(access, ["Регламент.txt"])
    XCTAssertEqual(m.docs.count, 1)
    XCTAssertEqual(m.docs.first?.revision, live.revision)
    XCTAssertEqual(m.docs.first?.managed, true)
    XCTAssertEqual(m.docs.first?.text, live.text)
  }
}
