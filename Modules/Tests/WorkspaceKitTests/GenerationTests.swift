import XCTest
@testable import WorkspaceKit

@MainActor final class GenerationTests: XCTestCase {
  @MainActor final class Scenario {
    let a = Model.empty(name: "Команда")
    let b = Model.empty(name: "Лаборатория")
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Расписание", filename: "Работа.md")
    let body = WorkspacePassage(id: "C9", location: "Страница 2", text: "Согласовали фиолетовый трамвай.")
    var requests: [WorkspaceGeneration.Request] = []
    var sent = 0
    var cancelled = 0
    var blocked = false
    var privacy = false
    var db: Library!

    init() {
      let gate = WorkspaceGeneration { [unowned self] turn in
        self.requests.append(turn)
        let allowed: [WorkspaceGeneration.Owner] = [
          .init(id: a.uid, name: a.name, policy: blocked ? .denied : .ask),
          .init(id: b.uid, name: b.name, policy: .ask)
        ]
        let snippets: [WorkspaceGeneration.Snippet] = turn.direct ? [] :
          [.init(id: "S1", title: "Расписание", body: "НЕ ХРАНИТЬ ПРЕДПРОСМОТР", details: "Страница 2")]
        return .init(id: UUID(), owners: allowed, provider: "Тест", snippets: snippets, summary: "",
                     send: { [unowned self] approvals in
          try turn.validate()
          guard !self.privacy else { throw GenerationIssue.cancelled }
          XCTAssertEqual(approvals, [self.a.uid, self.b.uid])
          self.sent += 1
          let ref = WorkspaceGeneration.Reference(label: "S1", owner: self.b.uid, match: .init(
            source: .document(self.file), passage: self.body, semantic: false))
          return .init(text: "Готово", citations: turn.direct ? [] : [ref], insufficient: false)
        }, cancel: { [unowned self] in self.cancelled += 1 })
      }
      let (owner, document, passage) = (b.uid, file, body)
      let knowledge = WorkspaceKnowledge(read: { _, _ in [passage] }, lookup: { _, _ in .init(entries: []) },
        extract: { _ in XCTFail(); return [] },
        groupLookup: { owners, _ in
          guard owners.contains(owner) else { return .init(entries: []) }
          return .init(entries: [.init(source: .document(document), passage: passage, semantic: false, ownerID: owner)])
        }, generation: gate, enqueue: { _, _ in XCTFail() })
      db = Library(location: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), knowledge: knowledge)
      db.projects = [a, b]
      for item in db.projects { item.linked = true; db.wire(item) }
      b.availableDocuments = [file]
      a.scope = "Все проекты"
    }
    func clean() {
      db.pending?.cancel()
      if let file = db.url { try? FileManager.default.removeItem(at: file) }
    }
    func ask(_ mode: ReplyMode, _ question: String = "Где фиолетовый трамвай?") async throws -> UUID {
      a.replyMode = mode
      a.threads[a.current].draft = question
      a.send()
      let id = try XCTUnwrap(a.threads[a.current].messages.last?.id)
      await a.answerTasks[id]?.value
      return id
    }
  }

  func testServerQuestionRetainsSelectedDocumentAndTranscriptPassage() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    x.a.availableDocuments = [x.file]
    let event = WorkspaceRecording(id: "stops", name: "Расписание", date: .now)
    x.a.recordingSource = .init(list: { _ in [event] })
    var ref = Attachment(event, stamp: "00:17", key: "17.1#3")
    ref.recordingDigest = WorkspaceMemory.lineDigest("Здесь остановка.")
    ref.recordingFragment = "call-3"
    x.a.attach(Attachment(x.file, passage: x.body))
    x.a.attach(ref)
    _ = try await x.ask(.sources)
    let request = try XCTUnwrap(x.requests.first)
    XCTAssertEqual(request.sources, [.document(x.file), .recording(event.id)])
    XCTAssertEqual(request.passages, [
      .document(x.file, fragment: "C9"),
      .recording(id: event.id, start: 17.1, lineDigest: WorkspaceMemory.lineDigest("Здесь остановка."), fragment: "call-3")
    ], "В запрос к модели должны попасть только указанные фрагменты")
    XCTAssertEqual(x.sent, 0)
  }

  func testAmbiguousLegacyPinCannotBecomeAnUnrestrictedServerRequest() async throws {
    let x = Scenario(); defer { x.clean() }
    let event = WorkspaceRecording(id: "m", name: "Расписание", date: .now)
    x.a.recordingSource = .init(list: { _ in [event] })
    x.a.attach(Attachment(event, stamp: "00:17", key: "17.1#3"))
    _ = try await x.ask(.sources)
    XCTAssertTrue(x.requests.isEmpty)
    XCTAssertEqual(x.sent, 0)
  }

  func testTitleDoesNotTurnTheRequestedDocumentsIntoASourceFilter() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    let event = WorkspaceRecording(id: "results", name: "Итоги конференции", date: .now)
    x.a.recordingSource = .init(list: { _ in [event] })
    _ = try await x.ask(.sources, "Кто подготовит документы к пятнице на встрече «Итоги конференции»?")
    let query = try XCTUnwrap(x.requests.first)
    XCTAssertEqual(query.sources, [.recording(event.id)])
    XCTAssertNil(query.literal)
    XCTAssertTrue(query.retrieval?.contains("подготовит") == true)
    XCTAssertTrue(query.retrieval?.contains("документ") == true)
    XCTAssertFalse(query.summarize)
  }

  func testTitleWithWordResultsDoesNotTurnQuestionIntoSummary() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    let event = WorkspaceRecording(id: "results", name: "Итоги конференции", date: .now)
    x.a.recordingSource = .init(list: { _ in [event] })
    _ = try await x.ask(.sources, "Что решили на встрече «Итоги конференции»?")
    let query = try XCTUnwrap(x.requests.first)
    XCTAssertFalse(query.summarize)
    XCTAssertNil(query.literal)
    XCTAssertTrue(query.retrieval?.contains("решил") == true)
  }

  func testFileNameIsNotSearchedInsidePinnedContentsWhenReturningFromPreview() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    x.a.availableDocuments = [x.file]
    x.a.attach(Attachment(x.file))
    let question = "Что написано в файле «Работа.md» про трамвай?"
    let id = try await x.ask(.sources, question)
    XCTAssertFalse(try XCTUnwrap(x.requests.first).summarize)
    x.a.reprepare(id, local: true)
    await x.a.answerTasks[id]?.value
    XCTAssertTrue(x.a.threads[0].messages.last?.answer.contains("фиолетовый") == true)
    XCTAssertEqual(x.sent, 0)
    x.a.attach(Attachment(x.file))
    _ = try await x.ask(.local, question)
    XCTAssertTrue(x.a.threads[0].messages.last?.answer.contains("фиолетовый") == true)
    XCTAssertEqual(x.a.threads[0].messages.last?.question, question)
  }

  func testForeignLocalCitationOpensTheRightProjectAndTheRightVersion() async throws {
    let x = Scenario(); defer { x.clean() }
    _ = try await x.ask(.local)
    let message = try XCTUnwrap(x.a.threads[0].messages.first)
    XCTAssertTrue(message.answer.contains("Согласовали фиолетовый"))
    let citation = try XCTUnwrap(message.citations.first)
    XCTAssertEqual(citation.ownerID, x.b.uid)
    x.a.view(citation)
    XCTAssertTrue(x.db.m === x.b)
    XCTAssertEqual(x.b.readingDocument?.document, x.file)
    XCTAssertEqual(x.b.readingDocument?.segmentKey, "C9")
    XCTAssertEqual(x.sent, 0)
    XCTAssertTrue(x.requests.isEmpty)
  }

  func testCardIsEphemeralBoundToChatAndConsumesAllApprovalsExactlyOnce() async throws {
    let x = Scenario(); defer { x.clean() }
    let id = try await x.ask(.sources)
    let preview = try XCTUnwrap(x.a.previews[id])
    let approvals = Set([x.a.uid, x.b.uid])
    XCTAssertEqual(x.requests.first?.projects, approvals)
    XCTAssertEqual(x.a.threads[0].messages[0].status, .prepared)
    XCTAssertTrue(x.db.persist())
    let data = try Data(contentsOf: XCTUnwrap(x.db.url))
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("НЕ ХРАНИТЬ ПРЕДПРОСМОТР"))
    let copy = Library(location: x.db.url)
    XCTAssertTrue(copy.m.previews.isEmpty)
    XCTAssertEqual(copy.m.threads[0].messages[0].status, .stopped)
    x.a.confirmGeneration(id, previewID: preview.id, approved: [x.a.uid])
    x.a.confirmGeneration(id, previewID: UUID(), approved: approvals)
    x.a.newChat()
    x.a.confirmGeneration(id, previewID: preview.id, approved: approvals)
    XCTAssertEqual(x.sent, 0)
    XCTAssertTrue(x.a.answerTasks.isEmpty)
    x.a.show(0)
    x.a.confirmGeneration(id, previewID: preview.id, approved: approvals)
    x.a.confirmGeneration(id, previewID: preview.id, approved: approvals)
    await x.a.answerTasks[id]?.value
    XCTAssertEqual(x.sent, 1)
    XCTAssertTrue(x.a.previews.isEmpty)
    let message = x.a.threads[0].messages[0]
    XCTAssertEqual(message.answer, "Готово")
    XCTAssertEqual(message.citations.first?.ownerID, x.b.uid)
    XCTAssertEqual(message.citations.first?.segmentKey, "C9")
    XCTAssertTrue(message.citations[0].name.hasPrefix("[S1]"))
  }

  func testNoNetworkFallbackWhenBlockedAndNoLeakFromUntrackedSource() async throws {
    let x = Scenario(); defer { x.clean() }
    x.blocked = true
    let id = try await x.ask(.sources)
    let card = try XCTUnwrap(x.a.previews[id])
    x.a.confirmGeneration(id, previewID: card.id, approved: [x.b.uid])
    XCTAssertTrue(x.a.answerTasks.isEmpty)
    x.a.reprepare(id, local: true)
    await x.a.answerTasks[id]?.value
    XCTAssertEqual(x.a.replyMode, .local)
    XCTAssertTrue(x.a.threads[0].messages[0].answer.contains("Согласовали"))
    let temp = Attachment(URL(fileURLWithPath: "/temporary/input-only.txt"))
    x.a.attach(temp)
    let previous = x.a.threads[0].messages.map(\.id)
    for mode in [ReplyMode.sources, .direct] {
      x.a.threads[0].draft = "Проверь текст"
      x.a.send(using: mode)
      XCTAssertFalse(x.a.warning.isEmpty)
      XCTAssertEqual(x.a.threads[0].messages.map(\.id), previous)
      XCTAssertEqual(x.a.threads[0].draft, "Проверь текст")
      XCTAssertEqual(x.a.threads[0].attachments, [temp])
      XCTAssertNil(x.a.responding)
      x.a.warning = ""
    }
    XCTAssertEqual(x.requests.count, 1)
    XCTAssertEqual(x.sent, 0)
  }

  func testArchivingHiddenProjectInvalidatesPreparedRequestAndStaleAction() async throws {
    let x = Scenario(); defer { x.clean() }
    let id = try await x.ask(.sources)
    let card = try XCTUnwrap(x.a.previews[id])
    x.db.archive(x.b)
    x.a.confirmGeneration(id, previewID: card.id, approved: [x.a.uid, x.b.uid])
    XCTAssertEqual(x.a.threads[0].messages[0].status, .stopped)
    XCTAssertThrowsError(try x.requests[0].validate())
    XCTAssertEqual(x.cancelled, 1)
    XCTAssertEqual(x.sent, 0)
  }

  func testLatestSelectionIsPinnedAcrossProjectsAndExpiresWhenSomethingNewArrives() async throws {
    let x = Scenario(); defer { x.clean() }
    let today = Date()
    let newer = WorkspaceRecording(id: "latest", name: "Итог", date: today)
    let older = WorkspaceRecording(id: "old", name: "Бюджет", date: today.addingTimeInterval(-3600))
    x.a.recordingSource = .init(list: { _ in [older] })
    x.b.recordingSource = .init(list: { _ in [newer] })
    let id = try await x.ask(.sources, "Что решили на последней встрече про бюджет?")
    let request = try XCTUnwrap(x.requests.first)
    XCTAssertEqual(request.projects, [x.a.uid, x.b.uid])
    XCTAssertEqual(request.sources, [.recording(newer.id)])
    XCTAssertEqual(request.retrieval, "бюджет")
    let card = try XCTUnwrap(x.a.previews[id])
    x.b.meetings = [.init(name: "Очная", text: "Локальная", date: today.addingTimeInterval(7200))]
    x.a.confirmGeneration(id, previewID: card.id, approved: [x.a.uid, x.b.uid])
    await x.a.answerTasks[id]?.value
    XCTAssertEqual(x.sent, 0)
    XCTAssertEqual(x.a.threads[0].messages[0].status, .failed)
    _ = try await x.ask(.sources, "Что решили на последней встрече?")
    XCTAssertEqual(x.requests.count, 1, "An untracked meeting may not silently fall back to an older record")
  }

  func testVersionQueryDoesNotOfferTheLastMeetingForUpload() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    x.a.availableDocuments = [x.file]
    x.a.recordingSource = .init(list: { _ in [.init(id: "other", name: "Приватная", date: .now)] })
    _ = try await x.ask(.sources, "Что записано в последней версии документа?")
    XCTAssertEqual(x.requests.first?.sources, [.document(x.file)])
    XCTAssertTrue(try XCTUnwrap(x.requests.first).summarize)
    XCTAssertEqual(x.sent, 0)
  }

  func testBroadSummaryAndLiteralStayDifferent() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"; x.a.availableDocuments = [x.file]
    x.a.attach(.init(x.file))
    let id = try await x.ask(.sources, "Сделай краткое резюме документа")
    XCTAssertTrue(try XCTUnwrap(x.requests.last).summarize)
    x.a.stopReply(id)
    x.a.attach(.init(x.file))
    let next = try await x.ask(.sources, "Что в документе про «синий маршрут»?")
    XCTAssertFalse(try XCTUnwrap(x.requests.last).summarize)
    XCTAssertEqual(x.requests.last?.literal, "синий маршрут")
    x.a.stopReply(next)
  }

  func testNamedDocumentIsNotConsentToSendEveryRow() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Тарифы", filename: "Тарифы.csv")
    x.a.availableDocuments = [file]
    for (question, narrow) in [
      ("Что в документе Тарифы про «Сирень»?", true),
      ("Что в документе Тарифы про Сирень?", true),
      ("Кратко о строке 42 в документе Тарифы", true),
      ("Что в документе Тарифы?", false)
    ] {
      x.a.attach(.init(file))
      let reply = try await x.ask(.sources, question)
      let request = try XCTUnwrap(x.requests.last)
      XCTAssertEqual(request.summarize, !narrow, question)
      if narrow { XCTAssertFalse(try XCTUnwrap(request.retrieval).contains("тариф")) }
      x.a.stopReply(reply)
    }
  }

  func testQuotedFilenameNarrowsAnExplicitRequestButQuotedContentRemainsLiteral() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.scope = "Весь проект"
    x.a.availableDocuments = [x.file]
    let first = try await x.ask(.sources, "Что сказано в файле «Работа.md» про график?")
    let request = try XCTUnwrap(x.requests.last)
    XCTAssertEqual(request.sources, [.document(x.file)])
    XCTAssertNil(request.literal)
    XCTAssertEqual(request.retrieval, "график")
    XCTAssertFalse(request.summarize)
    x.a.stopReply(first)
    x.a.attach(.init(x.file))
    let second = try await x.ask(.sources, "Что сказано в документе про «Расписание»?")
    let next = try XCTUnwrap(x.requests.last)
    XCTAssertEqual(next.literal, "расписание")
    XCTAssertFalse(next.summarize)
    x.a.stopReply(second)
  }

  func testLocalRecentQueryPinsExactMeetingAcrossProjects() async throws {
    let x = Scenario(); defer { x.clean() }
    let young = WorkspaceRecording(id: "Y", name: "Общее", date: .now)
    let old = WorkspaceRecording(id: "O", name: "Общее", date: .distantPast)
    x.b.recordingSource = .init(list: { _ in [old, young] }, transcript: { _, id in
      [.init(time: "12:01", speaker: "А", text: id == "Y" ? "Решили заказать образцы." : "Бюджет согласовали в пятницу.")]
    })
    for scope in ["Все проекты", "Весь проект"] {
      if scope == "Весь проект" { x.a.recordingSource = x.b.recordingSource }
      x.a.scope = scope
      _ = try await x.ask(.local, "Что решили на самой свежей встрече про бюджет?")
      let missing = try XCTUnwrap(x.a.threads[0].messages.last)
      XCTAssertTrue(missing.answer.contains("не нашёл"))
      XCTAssertTrue(missing.citations.isEmpty)
      _ = try await x.ask(.local, "Что решили на последней записи?")
      let found = try XCTUnwrap(x.a.threads[0].messages.last)
      XCTAssertTrue(found.answer.contains("образцы"))
      XCTAssertEqual(found.citations.first?.recordingID, young.id)
      XCTAssertEqual(found.citations.first?.ownerID, scope == "Все проекты" ? x.b.uid : nil)
    }
  }

  func testReturningDirectQuestionOnlyPrefillsTheVisibleEditor() async throws {
    let x = Scenario(); defer { x.clean() }
    let minutes = Minutes(name: "План", text: "Здесь ничего нет")
    x.a.meetings = [minutes]
    x.a.scopeMeeting = minutes.id
    x.a.scope = "Только встреча"
    let id = try await x.ask(.direct)
    x.a.reprepare(id, local: true)
    XCTAssertEqual(x.a.replyMode, .local)
    XCTAssertEqual(x.a.scopeMeeting, minutes.id)
    XCTAssertEqual(x.a.threads[0].draft, "Где фиолетовый трамвай?")
    XCTAssertTrue(x.a.answerTasks.isEmpty)
    XCTAssertEqual(x.a.threads[0].messages[0].status, .stopped)
    x.a.send()
    if let next = x.a.threads[0].messages.last { await x.a.answerTasks[next.id]?.value }
    XCTAssertEqual(x.a.threads[0].messages.last?.selectedSources?.first?.meetingID, minutes.id)
    XCTAssertFalse(x.a.threads[0].messages.last?.answer.contains("Согласовали") ?? true)
    XCTAssertEqual(x.sent, 0)
  }

  func testPermissionsRouteContainsOnlyBlockedOwners() async throws {
    let x = Scenario(); defer { x.clean() }
    x.blocked = true
    let id = try await x.ask(.sources)
    let card = try XCTUnwrap(x.a.previews[id])
    XCTAssertEqual(card.permissionRoute(current: x.b.uid), .permissions([x.a.uid], x.a.uid))
    x.a.stopReply(id)
  }

  func testLongRecordingExcerptAndEqualTimeOpenTheRightReplica() throws {
    let x = Scenario(); defer { x.clean() }
    let recent = WorkspaceRecording(id: "meet", name: "Релиз", date: Date())
    let phrase = "Единственный искомый фрагмент"
    let text = String(repeating: "А", count: 1201) + phrase
    let lines = [
      WorkspaceLine(time: "00:10", speaker: "А", text: "А", key: "10.2#0"),
      WorkspaceLine(time: "00:10", speaker: "Б", text: "  " + text + "  ", key: "10.2#1"),
      WorkspaceLine(time: "00:59", speaker: "А", text: phrase, key: "59.0#2")
    ]
    x.a.recordingSource = .init(list: { _ in [recent] }, transcript: { _, _ in lines })
    let hit = WorkspaceMatch(source: .recording(id: recent.id, start: 10.2),
      passage: .init(id: "k", location: "10", text: phrase), semantic: false)
    XCTAssertEqual(x.a.resolve(hit)?.segmentKey, "10.2#1")
    x.a.recordingSource = .init(list: { _ in [recent] }, transcript: { _, _ in [lines[0], lines[2]] })
    XCTAssertNil(x.a.resolve(hit))
  }

  func testRemovingALocalAttachmentOrLeavingTaskScopeDoesNotReactivateTheCloud() {
    let x = Scenario(); defer { x.clean() }
    let local = Attachment(URL(fileURLWithPath: "/temporary/one-time.txt"))
    x.a.replyMode = .sources
    x.a.threads[0].attachments.append(local)
    XCTAssertEqual(x.a.replyMode, .local)
    x.a.threads[0].attachments.removeAll()
    XCTAssertEqual(x.a.replyMode, .local)
    x.a.replyMode = .sources
    x.a.attach(x.a.routed(Attachment(x.file), in: x.b))
    XCTAssertEqual(x.a.replyMode, .local)
    x.a.threads[0].attachments.removeAll()
    XCTAssertEqual(x.a.replyMode, .local)
    for scope in ["Только задачи", "Только встреча"] {
      x.a.replyMode = .sources
      XCTAssertEqual(x.a.replyMode, .sources)
      x.a.scope = scope
      XCTAssertEqual(x.a.replyMode, .local)
      x.a.scope = "Весь проект"
      XCTAssertEqual(x.a.replyMode, .local)
    }
    XCTAssertTrue(x.requests.isEmpty)
    XCTAssertEqual(x.sent, 0)
  }

  func testDraftKeepsItsFilesAndLocalChoiceWhenReopeningAnOldRequest() async throws {
    let x = Scenario(); defer { x.clean() }
    x.a.availableDocuments = [x.file]
    let attachment = Attachment(x.file)
    x.a.replyMode = .direct
    x.a.attach(attachment)
    XCTAssertEqual(x.a.replyMode, .local)
    x.a.replyMode = .direct
    XCTAssertEqual(x.a.replyMode, .local)
    XCTAssertFalse(x.a.warning.isEmpty)
    x.a.warning = ""
    let question = "Что написано про трамвай?"
    let id = try await x.ask(.sources, question)
    XCTAssertEqual(x.requests.count, 1)
    x.a.stopReply(id)
    x.a.replyMode = .local
    x.a.restoreQuestion(id)
    XCTAssertEqual(x.a.replyMode, .local)
    XCTAssertEqual(x.a.threads[0].attachments, [attachment])
    XCTAssertEqual(x.a.threads[0].draft, question)
    x.a.send(using: .direct)
    XCTAssertEqual(x.a.threads[0].messages.count, 1)
    XCTAssertEqual(x.a.threads[0].attachments, [attachment])
    XCTAssertEqual(x.a.threads[0].draft, question)
    XCTAssertFalse(x.a.warning.isEmpty)
    XCTAssertEqual(x.requests.count, 1)
    XCTAssertEqual(x.sent, 0)
  }

  func testDirectQuestionCannotInheritAnOldCitationOrProjectGroup() async throws {
    let x = Scenario(); defer { x.clean() }
    _ = try await x.ask(.local)
    let id = try await x.ask(.direct)
    let request = try XCTUnwrap(x.requests.first)
    XCTAssertNil(request.projects)
    XCTAssertTrue(request.sources.isEmpty)
    XCTAssertTrue(request.direct)
    x.a.stopReply(id)
    XCTAssertEqual(x.cancelled, 1)
    XCTAssertEqual(x.sent, 0)
  }
}
