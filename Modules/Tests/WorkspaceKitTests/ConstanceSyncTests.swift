import Foundation
import XCTest
@testable import WorkspaceKit

@MainActor final class TestBoard: ConstanceAPI {
  let endpoint = try! ConstanceEndpoint("https://constance.test")
  let environment: ConstanceEnvironment
  init(environmentID: UUID = UUID()) {
    environment = ConstanceEnvironment(id: environmentID, name: "Орбита")
  }
  lazy var columns = ["Запланировано", "Сейчас", "Готово"].enumerated().map {
    ConstanceColumn(id: UUID(), environmentId: environment.id, title: $0.element, position: $0.offset)
  }
  lazy var rows = [ConstanceCard(id: UUID(), columnId: columns[0].id, title: "Смета", description: "Исходная",
                                  plannedDate: "2028-02-29", updatedAt: "1")]
  var denied = false
  var disconnected = false
  var failAfterWrite = false
  var onRead: (() -> Void)?
  var onWrite: (() -> Void)?
  var blockedBeforeCreate = false
  var uncertainBeforeCreate = false
  var actions: [String] = []
  var keys: [String:Data] = [:]
  var vaultWrites = 0
  var vaultDenied = false
  var vault: WorkspaceConstance {
    WorkspaceConstance(read: { [unowned self] id in
      if self.vaultDenied { throw ConstanceProblem.keychain }
      return self.keys[id]
    }, write: { [unowned self] data, id in
      if self.vaultDenied { throw ConstanceProblem.keychain }
      self.vaultWrites += 1
      self.keys[id] = data
    })
  }
  var knowledge: WorkspaceKnowledge {
    .init(read: { _,_ in [] }, lookup: { _,_ in .init(entries: []) }, extract: { _ in [] },
          constance: vault, enqueue: { _,_ in })
  }
  func connected() throws -> Model {
    let m = Model.empty(name: "Орбита")
    m.knowledge = knowledge
    try m.connectBoard(config(m), board: snapshot, key: "test-board-key-not-for-storage")
    return m
  }
  func config(_ m: Model) -> ConstanceConfig {
    .init(project: m.uid, endpoint: endpoint, environment: environment, mapping: .init(columns))
  }
  var snapshot: ConstanceBoard { .init(environment: environment, columns: columns, tasks: rows) }
  func environments() async throws -> [ConstanceEnvironment] { [environment] }
  func board(_ id: UUID) async throws -> ConstanceBoard {
    guard id == environment.id else { throw ConstanceProblem.invalid }
    await Task.yield()
    onRead?()
    if disconnected { throw ConstanceProblem.unavailable }
    if denied { throw ConstanceProblem.permission }
    return snapshot
  }
  func after(_ action: String) throws {
    actions.append(action)
    onWrite?()
    if failAfterWrite {
      failAfterWrite = false
      throw URLError(.networkConnectionLost)
    }
  }
  func create(_ value: ConstanceFields, column: UUID, marker: UUID) async throws -> ConstanceCard {
    if blockedBeforeCreate { throw ConstanceProblem.permission }
    if uncertainBeforeCreate { actions.append("interrupted"); throw URLError(.networkConnectionLost) }
    let card = ConstanceCard(id: UUID(), columnId: column, title: value.title, description: value.description(marker: marker),
                             plannedDate: value.plannedDate, updatedAt: "1")
    rows.append(card)
    try after("create")
    return card
  }
  func edit(_ id: UUID, value: ConstanceFields, marker: UUID?) async throws -> ConstanceCard {
    let i = try XCTUnwrap(rows.firstIndex { $0.id == id })
    rows[i].title = value.title
    rows[i].description = value.description(marker: marker)
    rows[i].plannedDate = value.plannedDate
    rows[i].updatedAt += "e"
    try after("edit")
    return rows[i]
  }
  func move(_ id: UUID, column: UUID, position: Int) async throws {
    let i = try XCTUnwrap(rows.firstIndex { $0.id == id })
    rows[i].columnId = column
    rows[i].updatedAt += "m"
    try after("move")
  }
  func delete(_ id: UUID) async throws {
    rows.removeAll { $0.id == id }
    try after("delete")
  }
}

@MainActor final class ConstanceSyncTests: XCTestCase {
  private func review(_ m: Model, _ id: Int) throws -> ConstanceReplica.Review {
    try XCTUnwrap(try m.constance?.review(id, work: m.work))
  }
  private func failure(_ problem: ConstanceProblem, _ block: () async throws -> Void) async {
    do { try await block(); XCTFail("Ожидалась ошибка \(problem)") }
    catch { XCTAssertEqual(error as? ConstanceProblem, problem) }
  }

  func testResolvingOneOfTwoConflictsNeverLeavesAnOldBadge() async throws {
    let board = TestBoard()
    board.rows.append(ConstanceCard(id: UUID(), columnId: board.columns[0].id, title: "Маршрут",
                                     description: "", plannedDate: nil, updatedAt: "1"))
    let m = try board.connected()
    for i in 0..<2 {
      m.work[i].stage = .doing
      board.rows[i].title += " с правками"
      board.rows[i].updatedAt = "2"
    }
    await m.syncNow(using: board)
    XCTAssertNil(m.syncError)
    let conflicts = try XCTUnwrap(m.constance).reviews(for: m.work)
    XCTAssertEqual(conflicts.map(\.reason), [.conflict, .conflict])
    for (index, row) in conflicts.enumerated() {
      try m.resolveBoardChange(row, keepingLocal: false)
      let remaining = try XCTUnwrap(m.constance).reviews(for: m.work)
      XCTAssertEqual(remaining.map(\.id), conflicts.dropFirst(index + 1).map(\.id))
      XCTAssertNil(m.syncMessage, "Сохранился старый счётчик после выбора версии Constance")
    }
    XCTAssertEqual(Set(m.work.map(\.name)), Set(board.rows.map(\.title)))
    XCTAssertEqual(m.work.map(\.stage), [.planned, .planned])
    XCTAssertTrue(board.actions.isEmpty)
  }

  func testStatusOnlyPreviewAndWriteKeepCardContentsLocal() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work[0].stage = .doing
    let move = try review(m, 1)
    let onlyStatus = try XCTUnwrap(move.outgoingPreview)
    XCTAssertTrue(onlyStatus.message.contains("только статус"), "Перенос показан как отправка содержимого")
    XCTAssertTrue(onlyStatus.message.contains("В работе"))
    XCTAssertNil(onlyStatus.description)
    XCTAssertTrue(board.actions.isEmpty)
    try m.approveBoardChange(move)
    await m.syncNow(using: board)
    XCTAssertEqual(board.actions, ["move"], "Вместе со статусом повторно отправлено описание")
    XCTAssertEqual(board.rows.first?.description, "Исходная")
    XCTAssertEqual(board.rows.first?.columnId, board.columns[1].id)
    XCTAssertNil(m.syncError)
    XCTAssertEqual(try m.constance?.reviews(for: m.work).count, 0)
  }

  func testConfirmationMatchesActualConstanceEditsAndCreation() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work[0].note = "Уточнить время"
    m.work[0].who = "Мария"
    let edit = try review(m, 1)
    XCTAssertEqual(edit.previewActionTitle, "Проверить отправку")
    let fields = try XCTUnwrap(edit.outgoingPreview)
    XCTAssertFalse(fields.message.contains("новая карточка"))
    XCTAssertFalse(fields.message.contains("статус"))
    XCTAssertEqual(fields.description, "Уточнить время\n\nИсполнитель (Голос) · Мария")
    try m.approveBoardChange(edit)
    await m.syncNow(using: board)
    XCTAssertEqual(board.actions, ["edit"])
    XCTAssertEqual(board.rows.first?.description, fields.description)

    m.work[0].stage = .done
    m.work[0].name = "Передать смету"
    let both = try review(m, 1)
    let combined = try XCTUnwrap(both.outgoingPreview)
    XCTAssertTrue(combined.message.contains("статус"))
    XCTAssertEqual(combined.description, fields.description)
    try m.approveBoardChange(both)
    await m.syncNow(using: board)
    XCTAssertEqual(board.actions, ["edit", "edit", "move"])
    XCTAssertEqual(board.rows.first?.columnId, board.columns[2].id)
    XCTAssertEqual(board.rows.first?.title, "Передать смету")

    m.work.append(Work(id: 2, name: "Отправить договор", prefix: "T"))
    m.high = 2
    let create = try review(m, 2)
    let preview = try XCTUnwrap(create.outgoingPreview)
    XCTAssertTrue(preview.message.contains("новая карточка"))
    XCTAssertTrue(preview.message.contains("Орбита"))
    XCTAssertTrue(preview.message.contains("без срока"), "Карточке без даты приписали срок")
    try m.approveBoardChange(create)
    await m.syncNow(using: board)
    XCTAssertEqual(board.actions, ["edit", "edit", "move", "create"])
    XCTAssertNotNil(board.rows.last?.metadata.marker)
    XCTAssertNil(board.rows.last?.plannedDate)
    XCTAssertNil(m.syncError)
  }

  func testCreatePreviewShowsTheDateSentToConstance() async throws {
    let board = TestBoard()
    let m = try board.connected()
    var task = Work(id: 2, name: "Получить отзыв", prefix: "T")
    task.due = "29 февраля 2028"
    m.work.append(task)
    m.high = 2
    let create = try review(m, 2)
    let preview = try XCTUnwrap(create.outgoingPreview)
    XCTAssertTrue(preview.message.contains(task.due), "В подтверждении пропала дата новой карточки")
    XCTAssertFalse(preview.message.contains("без срока"))
    try m.approveBoardChange(create)
    await m.syncNow(using: board)
    XCTAssertNil(m.syncError)
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertEqual(board.rows.last?.plannedDate, "2028-02-29")
  }

  func testChoosingMacAfterConflictComparesWithLiveBoardBeforeSending() async throws {
    let board = TestBoard()
    let a = try board.connected(), b = try board.connected()
    let original = try XCTUnwrap(board.rows.first)
    b.work[0].stage = .doing
    let oldMove = try review(b, 1)
    try b.approveBoardChange(oldMove)
    a.work[0].due = "18 августа 2029"
    a.work[0].who = "Галя"
    try a.approveBoardChange(review(a, 1))
    await a.syncNow(using: board)
    XCTAssertEqual(board.actions, ["edit"])
    XCTAssertEqual(board.rows.first?.metadata.assignee, "Галя")
    XCTAssertEqual(board.rows.first?.plannedDate, "2029-08-18")

    // The earlier move was approved before the collaborator changed the card.
    await b.syncNow(using: board)
    let conflict = try review(b, 1)
    XCTAssertEqual(conflict.reason, .conflict)
    XCTAssertEqual(conflict.previewActionTitle, "Проверить отправку из «Голоса»",
                   "В конфликте не указана версия для отправки")
    let checked = try await ConstanceReviewView.Confirmation(conflict, in: b)
    XCTAssertEqual(checked.item, conflict)
    XCTAssertEqual(board.actions, ["edit"])
    XCTAssertNil(b.constance?.records[conflict.id]?.intent)
    await failure(.changed) { _ = try await ConstanceReviewView.Confirmation(oldMove, in: b) }
    XCTAssertThrowsError(try b.approveBoardChange(oldMove))
    XCTAssertEqual(conflict.peer?.plannedDate, "2029-08-18")
    XCTAssertEqual(conflict.local?.plannedDate, original.plannedDate)
    let preview = try XCTUnwrap(conflict.outgoingPreview)
    XCTAssertTrue(preview.message.contains("срок") && preview.message.contains("статус"),
                  "При конфликте подтверждение скрыло замену срока на доске")
    XCTAssertEqual(preview.description, original.description)
    XCTAssertEqual(board.actions, ["edit"])

    try b.approveBoardChange(conflict)
    await b.syncNow(using: board)
    XCTAssertNil(b.syncError)
    XCTAssertEqual(board.actions, ["edit", "edit", "move"])
    XCTAssertEqual(board.rows.map(\.id), [original.id])
    XCTAssertEqual(board.rows.first?.plannedDate, original.plannedDate)
    XCTAssertEqual(board.rows.first?.description, original.description)
    XCTAssertEqual(board.rows.first?.columnId, board.columns[1].id)
    await b.syncNow(using: board)
    await a.syncNow(using: board)
    XCTAssertEqual(board.actions, ["edit", "edit", "move"])
    XCTAssertEqual(try a.work.first?.constanceFields(), try b.work.first?.constanceFields())
    XCTAssertEqual(try b.constance?.reviews(for: b.work).count, 0)
  }

  func testImportByIdentityPreservesLinksAndSubtasksAndNeverSends() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let id = try XCTUnwrap(m.work.first?.id)
    m.work[0].parts = [.init(name: "Проверка")]
    m.work[0].links = [Attachment(Minutes(name:"Смета", text:"Согласовано"))]
    board.rows[0].title = "Новая смета"
    board.rows[0].description = "Пояснение\n\nИсполнитель (Голос) · Мария"
    board.rows[0].columnId = board.columns[1].id
    for _ in 0..<2 { try await m.syncBoard(using: board) }
    XCTAssertEqual(m.work.map(\.id), [id])
    XCTAssertEqual(m.work.first?.name, "Новая смета")
    XCTAssertEqual(m.work.first?.stage, .doing)
    XCTAssertEqual(m.work.first?.due, "29 февраля 2028")
    XCTAssertEqual(m.work.first?.who, "Мария")
    XCTAssertEqual(m.work.first?.parts.first?.name, "Проверка")
    XCTAssertEqual(m.work.first?.links?.count, 1)
    XCTAssertTrue(board.actions.isEmpty)
    XCTAssertEqual(board.keys.count, 1)
    let data = try JSONEncoder().encode(ProjectData(m))
    XCTAssertNil(data.range(of: Data("test-board-key-not-for-storage".utf8)))
    try m.disconnectBoard()
    XCTAssertTrue(board.keys.isEmpty)
    XCTAssertNil(m.constance)
    try m.connectBoard(board.config(m), board: board.snapshot, key: "replacement")
    XCTAssertEqual(m.work.map(\.id), [id])
    XCTAssertEqual(board.actions, [])
  }

  func testOfflineApprovalAndLostCreateSurviveDiskRestartExactlyOnce() async throws {
    let board = TestBoard()
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "Workspace.json")
    let library = Library(location: url, knowledge: board.knowledge)
    defer { library.pending?.cancel() }
    let m = try board.connected()
    library.projects = [m]
    library.wire(m)
    m.work.append(.init(id: 2, name: "Смета", who: "Оля", origin: UUID(), agentSignature: "synthetic", prefix: "T"))
    m.high = 2
    try await m.syncBoard(using: board)
    XCTAssertEqual(board.rows.count, 1)
    let offer = try review(m, 2)
    XCTAssertEqual(offer.reason, .new)
    try m.approveBoardChange(offer)
    XCTAssertThrowsError(try m.approveBoardChange(offer))
    board.disconnected = true
    await failure(.unavailable) { try await m.syncBoard(using: board) }
    board.disconnected = false
    board.failAfterWrite = true
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    XCTAssertEqual(board.actions, ["create"])
    let reopened = Library(location: url, knowledge: board.knowledge)
    defer { reopened.pending?.cancel() }
    XCTAssertEqual(reopened.m.constance?.queued, 1)
    XCTAssertEqual(reopened.m.constance?.activity, ["Без подтверждения · 1"])
    do {
      try await reopened.m.syncBoard(using: board)
      try await reopened.m.syncBoard(using: board)
    } catch {
      XCTFail("После восстановления сети синхронизация должна завершиться. Получено \(type(of: error)).")
    }
    XCTAssertEqual(reopened.m.constance?.queued, 0)
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertEqual(reopened.m.work.map(\.id), [1,2])
    XCTAssertEqual(reopened.m.constance?.records[2]?.remoteID, board.rows.last?.id, "Ответ на потерянное создание должен привязаться к исходной задаче")
    XCTAssertEqual(board.rows.last?.metadata.assignee, "Оля")
  }

  func testStartingTwiceFromSameQueuedSnapshotUsesOneRemoteCardEvenAfterPeerEdit() async throws {
    for edit in [false, true] {
      let board = TestBoard()
      let a = try board.connected()
      a.work.append(.init(id: 2, name: "Компас"))
      try a.approveBoardChange(review(a, 2))
      let saved = try JSONEncoder().encode(ProjectData(a))
      let b = try JSONDecoder().decode(ProjectData.self, from: saved).restore()
      try await a.syncBoard(using: board)
      if edit { board.rows[1].title = "Наружная правка" }
      try await b.syncBoard(using: board)
      XCTAssertEqual(board.actions, ["create"])
      XCTAssertEqual(board.rows.count, 2)
      for m in [a, b] {
        XCTAssertEqual(m.work.map(\.id), [1,2])
        XCTAssertEqual(m.constance?.records[2]?.remoteID, board.rows[1].id)
      }
      if edit {
        XCTAssertEqual(try review(b, 2).reason, .conflict)
        XCTAssertEqual(b.work.last?.name, "Компас")
      } else { XCTAssertEqual(b.constance?.queued, 0) }
    }
  }

  func testReceiptSurvivesMarkerRemovalBetweenCreateAndTheFirstRead() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work.append(.init(id: 2, name: "Компас"))
    try m.approveBoardChange(review(m, 2))
    board.onWrite = { board.rows[1].description = "Комментарий с другого устройства" }
    defer { board.onWrite = nil }
    try await m.syncBoard(using: board)
    try await m.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertEqual(m.work.map(\.id), [1, 2])
    XCTAssertEqual(m.constance?.records[2]?.remoteID, board.rows[1].id)
    XCTAssertEqual(try review(m, 2).reason, .conflict)
  }

  func testRestoringALocalOnlyTaskNeedsFreshApprovalAcrossRestart() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let config = try XCTUnwrap(m.constance?.config)
    let local = Work(id: 2, name: "Местная задача")
    m.work.append(local)
    try m.approveBoardChange(review(m, 2))
    board.rows.append(.init(id: UUID(), columnId: board.columns[1].id, title: "Соседняя задача",
                            description: "Другая карточка", plannedDate: nil, updatedAt: "2"))
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    try m.resolveBoardChange(review(m, 2), keepingLocal: true)
    let reopened = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
    reopened.work[1].name = "Задача после правки"
    try await reopened.syncBoard(using: board)
    XCTAssertTrue(board.actions.isEmpty)
    XCTAssertTrue(try XCTUnwrap(reopened.constance).ignored.contains(2))
    XCTAssertNil(try reopened.constance?.review(2, work: reopened.work))
    XCTAssertThrowsError(try reopened.resumeBoardTask(local, on: config))
    XCTAssertThrowsError(try reopened.resumeBoardTask(reopened.work[1], on: board.config(Model.empty(name: m.name))))
    let current = reopened.work[1]
    try reopened.resumeBoardTask(current, on: config)
    XCTAssertThrowsError(try reopened.resumeBoardTask(current, on: config))
    try await reopened.syncBoard(using: board)
    XCTAssertEqual(try review(reopened, 2).reason, .new)
    XCTAssertEqual(reopened.constance?.queued, 0)
    XCTAssertTrue(board.actions.isEmpty)
    try reopened.approveBoardChange(review(reopened, 2))
    try await reopened.syncBoard(using: board)
    try await reopened.syncBoard(using: board)
    XCTAssertEqual(board.rows.map(\.title), ["Смета", "Соседняя задача", current.name])
    XCTAssertEqual(board.actions, ["create"])
  }

  func testResumeAfterLostReplyOnlyReconcilesAndNeverCreatesAgain() async throws {
    for late in [false, true] {
      let board = TestBoard()
      let m = try board.connected()
      let config = try XCTUnwrap(m.constance?.config)
      m.work.append(.init(id: 2, name: "Проверка"))
      try m.approveBoardChange(review(m, 2))
      board.failAfterWrite = true
      await failure(.uncertain) { try await m.syncBoard(using: board) }
      let ack = board.rows.removeLast()
      try m.resolveBoardChange(review(m, 2), keepingLocal: true)
      m.work[1].name = "Оставить правку"
      if !late { board.rows.append(ack) }
      try await m.syncBoard(using: board)
      XCTAssertEqual(m.work.count, 2)
      XCTAssertEqual(m.work[1].name, "Оставить правку")
      XCTAssertNil(try m.constance?.review(2, work: m.work))
      try m.resumeBoardTask(m.work[1], on: config)
      if late {
        await failure(.uncertain) { try await m.syncBoard(using: board) }
        let pending = try review(m, 2)
        XCTAssertEqual(pending.reason, .unknown)
        XCTAssertThrowsError(try m.approveBoardChange(pending))
        board.rows.append(ack)
      }
      try await m.syncBoard(using: board)
      XCTAssertEqual(m.work.map(\.name), ["Смета", "Оставить правку"])
      XCTAssertEqual(try review(m, 2).reason, .conflict)
      XCTAssertEqual(m.constance?.records[2]?.remoteID, ack.id)
      XCTAssertEqual(board.actions, ["create"])
      XCTAssertEqual(board.rows.count, 2)
    }
  }

  func testDeletingAnExcludedUnknownTaskUnblocksImportsAndKeepsItsLateReceipt() async throws {
    let board = TestBoard()
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "Workspace.json")
    let library = Library(location: url, knowledge: board.knowledge)
    defer { library.pending?.cancel() }
    let m = try board.connected()
    library.projects = [m]
    library.wire(m)
    m.work.append(.init(id: 2, name: "Финальный счёт"))
    m.high = 2
    try m.approveBoardChange(review(m, 2))
    board.failAfterWrite = true
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    let late = board.rows.removeLast()
    try m.resolveBoardChange(review(m, 2), keepingLocal: true)
    let other = ConstanceCard(id: UUID(), columnId: board.columns[0].id, title: "Проверка доставки", updatedAt: "1")
    board.rows.append(other)
    try await m.syncBoard(using: board, sendApproved: false)
    XCTAssertEqual(m.work.count, 2, "При живой локальной задаче карточке всё ещё нужна идентификация")
    m.eraseTask(2)
    try await m.syncBoard(using: board, sendApproved: false)
    let reopened = Library(location: url, knowledge: board.knowledge)
    defer { reopened.pending?.cancel() }
    for _ in 0..<2 { try await reopened.m.syncBoard(using: board) }
    XCTAssertEqual(reopened.m.work.map(\.name), ["Смета", "Проверка доставки"], "Удалённая задача заблокировала получение новых карточек")
    XCTAssertEqual(reopened.m.constance?.records[2]?.unconfirmedMarker, late.metadata.marker)
    XCTAssertNil(reopened.m.constance?.unassigned)
    board.rows.append(late)
    for _ in 0..<2 { try await reopened.m.syncBoard(using: board) }
    XCTAssertEqual(reopened.m.constance?.records[2]?.remoteID, late.id)
    XCTAssertEqual(reopened.m.work.map(\.name), ["Смета", "Проверка доставки"])
    XCTAssertEqual(try review(reopened.m, 2).reason, .conflict)
    XCTAssertEqual(board.actions, ["create"])
  }

  func testRestoringALateMarkerCannotClaimAnAlreadyImportedRemoteIDTwice() async throws {
    // Clearing the description can also remove the assignee. In that
    // case restoring it is a real remote edit, not just a metadata change.
    for assignee in ["Не назначен", "Я"] {
      let board = TestBoard(), m = try board.connected()
      let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appending(path: "Workspace.json")
      let l = Library(location: url, knowledge: board.knowledge)
      defer { l.pending?.cancel() }
      l.projects = [m]
      l.wire(m)
      m.work.append(.init(id: 2, name: "Финальный счёт", who: assignee))
      m.high = 2
      try m.approveBoardChange(review(m, 2))
      board.failAfterWrite = true
      await failure(.uncertain) { try await m.syncBoard(using: board) }
      let late = try XCTUnwrap(board.rows.last)
      XCTAssertNotNil(late.metadata.marker)
      try m.resolveBoardChange(review(m, 2), keepingLocal: true)
      board.rows[1].description = nil
      try await m.syncBoard(using: board, sendApproved: false)
      m.eraseTask(2)
      try await m.syncBoard(using: board, sendApproved: false)
      XCTAssertEqual(m.constance?.records[3]?.remoteID, late.id)
      m.work[1].name = "Локальная правка"
      XCTAssertTrue(l.persist())
      let restarted = Library(location: url, knowledge: board.knowledge)
      defer { restarted.pending?.cancel() }
      board.rows[1] = late
      do { for _ in 0..<2 { try await restarted.m.syncBoard(using: board) } }
      catch { return XCTFail("Возврат метки не должен блокировать сверку: \(error)") }
      let records = try XCTUnwrap(restarted.m.constance?.records)
      XCTAssertEqual(records.filter { $0.value.remoteID == late.id }.map(\.key), [3])
      XCTAssertNil(records[2])
      XCTAssertEqual(restarted.m.work.map(\.name), ["Смета", "Локальная правка"])
      XCTAssertEqual(board.actions, ["create"])
      let result = try review(restarted.m, 3)
      XCTAssertEqual(result.record?.base?.assignee, "Не назначен")
      XCTAssertEqual(result.peer?.assignee, assignee)
      XCTAssertEqual(result.reason, assignee == "Я" ? .conflict : .modified)
      board.rows[1].title = "Новая версия на доске"
      try await restarted.m.syncBoard(using: board)
      XCTAssertEqual(try review(restarted.m, 3).reason, .conflict)
      XCTAssertEqual(board.actions, ["create"])
    }
  }

  func testTwoLostRepliesCanExplicitlyExcludeOneUnrelatedCardAfterFreshReview() async throws {
    let board = TestBoard(), m = try board.connected()
    board.uncertainBeforeCreate = true
    for id in [2,3] {
      m.work.append(.init(id: id, name: "Отправка \(id)"))
      try m.approveBoardChange(review(m, id))
      await failure(.uncertain) { try await m.syncBoard(using: board) }
    }
    board.uncertainBeforeCreate = false
    let unrelated = ConstanceCard(id: UUID(), columnId: board.columns[0].id,
                                  title: "Пересчитать скидку", updatedAt: "1")
    board.rows.append(unrelated)
    try await m.syncBoard(using: board, sendApproved: false)
    XCTAssertEqual(m.work.count, 3)
    let stale = try review(m, 2)
    m.work[2].name = "Изменено на Mac"
    XCTAssertThrowsError(try m.importSeparateCard(unrelated, for: stale))
    let fresh = try review(m, 2)
    XCTAssertEqual(fresh.otherMatches.map(\.title), ["Изменено на Mac"])
    XCTAssertEqual(fresh.otherMatches.map(\.approvedTitle), ["Отправка 3"])
    try m.importSeparateCard(unrelated, for: fresh)
    XCTAssertThrowsError(try m.importSeparateCard(unrelated, for: fresh))
    for _ in 0..<2 { await failure(.uncertain) { try await m.syncBoard(using: board) } }
    XCTAssertEqual(m.work.map(\.name), ["Смета", "Отправка 2", "Изменено на Mac", "Пересчитать скидку"])
    XCTAssertEqual(m.constance?.records[4]?.remoteID, unrelated.id)
    XCTAssertNil(m.constance?.unassigned)
    XCTAssertEqual(m.constance?.queued, 2)
    XCTAssertEqual(board.actions, ["interrupted", "interrupted"])
  }

  func testUnrelatedCardCanBeImportedWithoutRetryingAnIndeterminatePost() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work.append(.init(id: 2, name: "Проверка зала"))
    try m.approveBoardChange(review(m, 2))
    board.uncertainBeforeCreate = true
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    board.uncertainBeforeCreate = false
    board.rows.append(.init(id: UUID(), columnId: board.columns[0].id,
                            title: "Оплата", updatedAt: "1"))
    try await m.syncBoard(using: board, sendApproved: false)
    let preview = try review(m, 2)
    board.rows[1].title = "Проверка оплаты"
    try await m.syncBoard(using: board, sendApproved: false)
    XCTAssertThrowsError(try m.importSeparateCard(board.rows[1], for: preview))
    let fresh = try review(m, 2)
    try m.importSeparateCard(board.rows[1], for: fresh)
    XCTAssertThrowsError(try m.importSeparateCard(board.rows[1], for: fresh))
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    XCTAssertEqual(m.work.map(\.name), ["Смета", "Проверка зала", "Проверка оплаты"])
    XCTAssertEqual(m.constance?.records[3]?.remoteID, board.rows[1].id)
    XCTAssertEqual(try review(m, 2).reason, .unknown)
    XCTAssertEqual(board.actions, ["interrupted"])
  }

  func testReceiptForANewIDSurvivesExclusionWhenTheVerificationReadFails() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let config = try XCTUnwrap(m.constance?.config)
    board.rows.removeAll()
    try await m.syncBoard(using: board)
    try m.approveBoardChange(review(m, 1))
    board.onWrite = { board.disconnected = true }
    defer { board.onWrite = nil }
    await failure(.unavailable) { try await m.syncBoard(using: board) }
    let id = try XCTUnwrap(board.rows.first?.id)
    try m.resolveBoardChange(review(m, 1), keepingLocal: true)
    let restored = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
    try restored.resumeBoardTask(restored.work[0], on: config)
    XCTAssertEqual(try review(restored, 1).record?.intent?.receipt, id)
    board.disconnected = false
    board.rows[0].description = "Дополнение"
    try await restored.syncBoard(using: board)
    XCTAssertEqual(try review(restored, 1).reason, .conflict)
    XCTAssertEqual(restored.work.count, 1)
    XCTAssertEqual(restored.constance?.records[1]?.remoteID, id)
    XCTAssertEqual(board.actions, ["create"])
  }

  func testLostRestoreDoesNotUseDeletedIDAsReceiptOrImportAnEditedCopy() async throws {
    for readWhileExcluded in [false, true] {
      let board = TestBoard()
      let m = try board.connected()
      let config = try XCTUnwrap(m.constance?.config)
      let old = board.rows.removeLast().id
      try await m.syncBoard(using: board)
      XCTAssertEqual(try review(m, 1).reason, .remoteRemoval)
      try m.approveBoardChange(review(m, 1))
      board.failAfterWrite = true
      await failure(.uncertain) { try await m.syncBoard(using: board) }
      try m.resolveBoardChange(review(m, 1), keepingLocal: true)
      let new = try XCTUnwrap(board.rows.first?.id)
      XCTAssertNotEqual(old, new)
      board.rows[0].description = "Внешняя правка"
      board.rows[0].title = "Смета на май"
      if readWhileExcluded {
        try await m.syncBoard(using: board)
        XCTAssertEqual(m.work.map(\.name), ["Смета"])
      }
      let resumed = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
      resumed.knowledge = board.knowledge
      try resumed.resumeBoardTask(resumed.work[0], on: config)
      await failure(.uncertain) { try await resumed.syncBoard(using: board) }
      let unresolved = try review(resumed, 1)
      XCTAssertNil(unresolved.record?.intent?.receipt)
      XCTAssertEqual(resumed.work.map(\.name), ["Смета"])
      XCTAssertEqual(unresolved.matches?.map(\.id), [new])
      try resumed.linkBoardCard(XCTUnwrap(unresolved.matches?.first), to: unresolved)
      let conflict = try review(resumed, 1)
      XCTAssertEqual(conflict.reason, .conflict)
      XCTAssertEqual(conflict.peer?.note, "Внешняя правка")
      try resumed.resolveBoardChange(conflict, keepingLocal: false)
      try await resumed.syncBoard(using: board)
      XCTAssertEqual(resumed.work.map(\.name), ["Смета на май"])
      XCTAssertEqual(resumed.constance?.records[1]?.remoteID, new)
      XCTAssertEqual(board.actions, ["create"])
    }
  }

  func testUnrelatedIncomingCardCanBeRuledOutBeforeFirstPostWithoutAutomaticRetry() async throws {
    for removed in [true, false] {
      let board = TestBoard()
      let m = try board.connected()
      m.work.append(.init(id: 2, name: "Местная задача"))
      try m.approveBoardChange(review(m, 2))
      let marker = try XCTUnwrap(m.constance?.records[2]?.intent?.id)
      board.rows.append(.init(id: UUID(), columnId: board.columns[1].id, title: "Соседняя задача",
                              description: "Автор с доски", plannedDate: nil, updatedAt: "2"))
      await failure(.uncertain) { try await m.syncBoard(using: board) }
      let old = try review(m, 2)
      if removed { board.rows.removeLast() } else { board.rows[1].title = "Соседняя правка" }
      try await m.syncBoard(using: board, sendApproved: false)
      XCTAssertThrowsError(try m.resolveBoardChange(old, keepingLocal: false))
      let reopened = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
      let current = try review(reopened, 2)
      var reads = 0
      board.onRead = { reads += 1 }
      try await reopened.rejectBoardMatches(current, using: board)
      board.onRead = nil
      XCTAssertEqual(reads, 1)
      XCTAssertEqual(reopened.work.map(\.name), ["Смета", "Местная задача"] + (removed ? [] : ["Соседняя правка"]))
      try await reopened.syncBoard(using: board)
      XCTAssertTrue(board.actions.isEmpty)
      XCTAssertEqual(try review(reopened, 2).reason, .new)
      XCTAssertEqual(reopened.work.map(\.name), ["Смета", "Местная задача"] + (removed ? [] : ["Соседняя правка"]))
      try reopened.approveBoardChange(review(reopened, 2))
      try await reopened.syncBoard(using: board)
      try await reopened.syncBoard(using: board)
      XCTAssertEqual(board.actions, ["create"])
      XCTAssertEqual(board.rows.last?.metadata.marker, marker)
      XCTAssertEqual(board.rows.last?.title, "Местная задача")
      XCTAssertEqual(reopened.constance?.records[2]?.remoteID, board.rows.last?.id)
    }
  }

  func testLastManualMatchImmediatelyImportsAllOtherCardsAndOnlyOnce() async throws {
    for count in [1, 2] {
      let board = TestBoard()
      let m = try board.connected()
      for i in 0..<count {
        let title = "Договор \(i + 1)"
        m.work.append(.init(id: i + 2, name: title, who: ConstanceFields.unassigned))
        try m.approveBoardChange(review(m, i + 2))
        board.rows.append(.init(id: UUID(), columnId: board.columns[0].id, title: title, updatedAt: "2"))
      }
      let extra = ConstanceCard(id: UUID(), columnId: board.columns[1].id, title: "Закупки", updatedAt: "3")
      board.rows.append(extra)
      await failure(.uncertain) { try await m.syncBoard(using: board) }
      XCTAssertEqual(m.work.count, count + 1)
      XCTAssertEqual(m.constance?.activity, ["Выбери карточку · \(count)"])
      for i in 0..<count {
        let preview = try review(m, i + 2)
        XCTAssertEqual(preview.record?.intent?.heldBeforePost, true)
        XCTAssertEqual(preview.matches?.count, count + 1 - i)
        XCTAssertEqual(preview.status, "Выбери карточку")
        XCTAssertFalse(m.work.contains { $0.name == extra.title })
        try m.linkBoardCard(board.rows[i + 1], to: preview)
      }
      XCTAssertTrue(board.actions.isEmpty)
      XCTAssertEqual(m.work.map(\.name), board.rows.map(\.title))
      XCTAssertEqual(m.constance?.records[count + 2]?.remoteID, extra.id)
      XCTAssertNil(m.constance?.unassigned)
      XCTAssertEqual(m.constance?.activity, [])
      XCTAssertTrue(try XCTUnwrap(m.constance).reviews(for: m.work).isEmpty)
      let reopened = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
      XCTAssertEqual(reopened.work.count, count + 2)
      try await reopened.syncBoard(using: board)
      XCTAssertTrue(board.actions.isEmpty)
      XCTAssertEqual(reopened.work, m.work)
    }
  }

  func testSecondClientCannotReplayAnUnmarkedCreateOverAnEditedRemote() async throws {
    let board = TestBoard()
    let a = try board.connected()
    a.work.append(.init(id: 2, name: "Компас"))
    try a.approveBoardChange(review(a, 2))
    let saved = try JSONEncoder().encode(ProjectData(a))
    let b = try JSONDecoder().decode(ProjectData.self, from: saved).restore()
    try await a.syncBoard(using: board)
    board.rows[1].description = "Внешняя правка"
    for _ in 0..<2 {
      await failure(.uncertain) { try await b.syncBoard(using: board) }
    }
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertEqual(board.rows.count, 2)
    XCTAssertEqual(b.work.map(\.id), [1, 2])
    XCTAssertEqual(try review(b, 2).reason, .unknown)
    XCTAssertEqual(board.rows[1].description, "Внешняя правка")
    let old = try XCTUnwrap(b.constance?.unassigned?.first)
    let preview = try review(b, 2)
    board.rows[1].title = "Другое имя"
    await failure(.uncertain) { try await b.syncBoard(using: board) }
    XCTAssertThrowsError(try b.linkBoardCard(old, to: preview))
    let current = try XCTUnwrap(b.constance?.unassigned?.first)
    try b.linkBoardCard(current, to: review(b, 2))
    XCTAssertThrowsError(try b.linkBoardCard(current, to: preview))
    let conflict = try review(b, 2)
    XCTAssertEqual(conflict.reason, .conflict)
    XCTAssertEqual(conflict.local?.title, "Компас")
    XCTAssertEqual(conflict.peer?.title, "Другое имя")
    try b.resolveBoardChange(conflict, keepingLocal: false)
    try await b.syncBoard(using: board)
    XCTAssertEqual(b.work.map(\.name), ["Смета", "Другое имя"])
    XCTAssertEqual(board.actions, ["create"])
  }

  func testDisconnectRestoresKeyWhenFileRevisionHasChanged() throws {
    let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let board = TestBoard()
    let host = Library(location: tmp.appending(path: "workspace.json"), knowledge: board.knowledge)
    defer { host.pending?.cancel() }
    let m = try board.connected()
    host.projects = [m]
    host.wire(m)
    XCTAssertTrue(host.persist())
    let stored = board.keys
    XCTAssertEqual(stored.count, 1)
    try Data("Одновременная правка".utf8).write(to: XCTUnwrap(host.url), options: .atomic)
    XCTAssertTrue(m.canSync)
    XCTAssertThrowsError(try m.disconnectBoard())
    XCTAssertEqual(board.keys, stored)
    XCTAssertTrue(host.blocked)
    XCTAssertNotNil(m.constance)
  }

  func testPersistenceFailureDoesNotClearTheAPIKeyOrTheOpenEditor() async throws {
    let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let board = TestBoard()
    let host = Library(location: tmp.appending(path: "workspace.json"), knowledge: board.knowledge)
    defer { host.pending?.cancel() }
    let m = try board.connected()
    host.projects = [m]
    host.wire(m)
    m.work.append(.init(id: 2, name: "Компас"))
    board.rows.removeAll()
    try await m.syncBoard(using: board)
    m.open(.task)
    m.selected = 1
    m.draftPart = "Сверить вывод"
    m.addingPart = true
    m.links = [Attachment(m.work[0])]
    let before = m.taskDraft
    let stored = board.keys
    let item = try review(m, 1)
    let approval = try m.previewBoardRemoval(item)
    let file = try XCTUnwrap(host.url)
    try Data("Другая версия".utf8).write(to: file, options: .atomic)
    XCTAssertThrowsError(try m.resolveBoardChange(item, keepingLocal: false, confirming: approval))
    XCTAssertEqual(m.selected, 1)
    XCTAssertTrue(m.addingPart)
    XCTAssertEqual(m.draftPart, "Сверить вывод")
    XCTAssertEqual(m.taskDraft.links, before.links)
    XCTAssertEqual(m.work.map(\.id), [1, 2])
    XCTAssertThrowsError(try m.disconnectBoard())
    XCTAssertEqual(board.keys, stored)
    XCTAssertNotNil(m.constance)
  }

  func testRevertingLocalEditWhileSendingDoesNotAcceptPartOfTheRemoteEdit() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let prior = m.work[0]
    m.work[0].name = "Изменено"
    m.work[0].stage = .done
    try m.approveBoardChange(review(m, 1))
    board.onWrite = { m.work[0] = prior }
    try await m.syncBoard(using: board)
    try await m.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["edit"])
    XCTAssertEqual(board.rows[0].title, "Изменено")
    XCTAssertEqual(m.work.first, prior)
    XCTAssertEqual(try review(m, 1).reason, .conflict)
  }

  func testUncertainCreateDoesNotBlockIndependentApproval() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work.append(.init(id: 2, name: "Неизвестный результат"))
    try m.approveBoardChange(review(m, 2))
    board.uncertainBeforeCreate = true
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    board.uncertainBeforeCreate = false
    await failure(.uncertain) { try await m.rejectBoardMatches(review(m, 2), using: board) }
    XCTAssertThrowsError(try m.resolveBoardChange(review(m, 2), keepingLocal: false))
    m.work.append(.init(id: 3, name: "Независимая"))
    try m.approveBoardChange(review(m, 3))
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    XCTAssertEqual(board.actions, ["interrupted", "create"])
    XCTAssertEqual(board.rows.map(\.title), ["Смета", "Независимая"])
    XCTAssertEqual(m.constance?.records[3]?.remoteID, board.rows.last?.id)
    XCTAssertEqual(try review(m, 2).reason, .unknown)
  }

  func testRevokedSourceDoesNotBlockUnrelatedApprovedCardOrLeakTheQuote() async throws {
    let f = AgentFixture(), board = TestBoard(), m = f.m
    m.constance = ConstanceReplica(config: board.config(m))
    try await m.syncBoard(using: board, sendApproved: false)
    m.work[0].links = [Attachment(f.doc)]
    m.work[0].note = "Только для участников"
    let id = m.work[0].id
    try m.approveBoardChange(review(m, id), grant: try await m.boardGrant(id))
    m.work.append(.init(id: 42, name: "Аренда зала"))
    try m.approveBoardChange(review(m, 42))
    f.secondOwner = true
    for _ in 1...2 {
      await failure(.restricted) { try await m.syncBoard(using: board) }
      XCTAssertEqual(try review(m, id).reason, .approved)
    }
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertEqual(board.rows.map(\.title), ["Смета", "Аренда зала"])
    XCTAssertFalse(board.rows.contains { $0.description?.contains("Только для участников") == true })
    XCTAssertEqual(m.constance?.records[42]?.remoteID, board.rows.last?.id)
    XCTAssertEqual(m.constance?.queued, 1)
  }

  func testQuotedCardRequiresAllSourceOwnersOnPreviewAndAgainBeforeEveryWrite() async throws {
    let f = AgentFixture(), board = TestBoard()
    let m = f.m
    m.constance = ConstanceReplica(config: board.config(m))
    try await m.syncBoard(using: board, sendApproved: false)
    m.work[0].links = [Attachment(f.doc)]
    m.work[0].note = "Секретный фрагмент"
    let offer = try review(m, 1)
    XCTAssertThrowsError(try m.approveBoardChange(offer))
    f.secondOwner = true
    do {
      _ = try await m.boardGrant(1)
      XCTFail("Запрет второго владельца должен блокировать предпросмотр отправки")
    } catch { XCTAssertEqual(error as? ConstanceProblem, .restricted) }
    f.secondOwner = false
    let grant = try await m.boardGrant(1)
    XCTAssertEqual(grant?.owners.count, 1)
    try m.approveBoardChange(offer, grant: grant)
    let data = try JSONEncoder().encode(ProjectData(m))
    let reopened = try JSONDecoder().decode(ProjectData.self, from: data).restore()
    reopened.knowledge = m.knowledge
    reopened.linked = true
    reopened.availableDocuments = [f.doc]
    f.secondOwner = true
    await failure(.restricted) { try await reopened.syncBoard(using: board) }
    f.secondOwner = false
    f.revision = "other"
    await failure(.restricted) { try await reopened.syncBoard(using: board) }
    XCTAssertTrue(board.actions.isEmpty)
    XCTAssertEqual(reopened.work[0].note, "Секретный фрагмент")
    try reopened.resolveBoardChange(review(reopened, 1), keepingLocal: false)
    try reopened.approveBoardChange(review(reopened, 1), grant: try await reopened.boardGrant(1))
    try await reopened.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["create"])
    XCTAssertTrue(board.rows.last?.description?.contains("Секретный фрагмент") == true)
  }

  func testRemoteRemovalCannotEraseLocalSubtasksAndDraftLinksWithoutSpecificConsent() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let task = m.work[0]
    m.work[0].parts = [.init(name: "Вычитать договор")]
    m.threads[0].attachments = [Attachment(task)]
    board.rows.removeAll()
    try await m.syncBoard(using: board)
    let change = try review(m, task.id)
    XCTAssertEqual(change.reason, .remoteRemoval)
    XCTAssertThrowsError(try m.resolveBoardChange(change, keepingLocal: false))
    XCTAssertEqual(m.work.first?.parts.count, 1)
    XCTAssertEqual(m.threads[0].attachments.map(\.taskID), [task.id])
    let first = try m.previewBoardRemoval(change)
    XCTAssertEqual(first.affected, 1)
    m.work[0].parts.append(.init(name: "Согласовать с юристом"))
    XCTAssertThrowsError(try m.resolveBoardChange(change, keepingLocal: false, confirming: first))
    XCTAssertEqual(m.work.first?.parts.count, 2)
    let second = try m.previewBoardRemoval(change)
    m.links = [Attachment(task)]
    XCTAssertThrowsError(try m.resolveBoardChange(change, keepingLocal: false, confirming: second))
    let actual = try m.previewBoardRemoval(change)
    XCTAssertEqual(actual.affected, 2)
    try m.resolveBoardChange(change, keepingLocal: false, confirming: actual)
    XCTAssertTrue(m.work.isEmpty)
    XCTAssertTrue(m.threads[0].attachments.isEmpty)
    XCTAssertTrue(m.links.isEmpty)
    XCTAssertThrowsError(try m.resolveBoardChange(change, keepingLocal: false, confirming: actual))
    XCTAssertTrue(board.actions.isEmpty)
  }

  func testRestoreAbortsWhenOriginalCardReturnsBeforeNetworkReconnect() async throws {
    let board = TestBoard()
    let m = try board.connected()
    let card = board.rows.removeFirst()
    try await m.syncBoard(using: board)
    let pending = try review(m, 1)
    XCTAssertEqual(pending.reason, .remoteRemoval)
    try m.approveBoardChange(pending)
    let restored = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
    board.rows.append(card)
    try await restored.syncBoard(using: board)
    XCTAssertEqual(restored.work.map(\.id), [1])
    XCTAssertEqual(restored.constance?.records[1]?.remoteID, card.id)
    XCTAssertEqual(restored.constance?.queued, 0)
    XCTAssertTrue(board.actions.isEmpty)
  }

  func testUnlinkingChipDoesNotDeclassifyQuotedTextAcrossRestart() async throws {
    let f = AgentFixture()
    f.secondOwner = true
    let board = TestBoard()
    let m = f.m
    m.constance = ConstanceReplica(config: board.config(m))
    m.propose("Бюджет только для команды", [Attachment(f.doc)], origin: UUID())
    m.links.removeAll()
    m.create()
    let id = try XCTUnwrap(m.work.last?.id)
    let restored = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
    restored.knowledge = m.knowledge
    restored.linked = true
    restored.availableDocuments = [f.doc]
    XCTAssertTrue(restored.work.last?.links?.isEmpty == true)
    XCTAssertTrue(restored.work.last?.note.contains("Бюджет") == true)
    await failure(.restricted) { _ = try await restored.boardGrant(id) }
    XCTAssertThrowsError(try restored.approveBoardChange(review(restored, id)))
    try await restored.syncBoard(using: board)
    XCTAssertTrue(board.actions.isEmpty)
  }

  func testTwoClientsCannotSilentlyOverwriteEachOtherOrEraseMissingRow() async throws {
    let board = TestBoard()
    let a = try board.connected(), b = try board.connected()
    a.work[0].name = "Альфа"
    b.work[0].name = "Бета"
    let stale = try review(b, 1)
    try a.approveBoardChange(review(a, 1))
    try b.approveBoardChange(stale)
    try await a.syncBoard(using: board)
    try await b.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["edit"])
    XCTAssertEqual(board.rows.first?.title, "Альфа")
    let conflict = try review(b, 1)
    XCTAssertEqual(conflict.local?.title, "Бета")
    XCTAssertEqual(conflict.peer?.title, "Альфа")
    XCTAssertEqual(conflict.reason, .conflict)
    XCTAssertThrowsError(try b.approveBoardChange(stale))
    try b.resolveBoardChange(conflict, keepingLocal: false)
    XCTAssertEqual(b.work.first?.name, "Альфа")
    a.eraseTask(1)
    try await a.syncBoard(using: board)
    XCTAssertEqual(board.rows.count, 1)
    let removal = try review(a, 1)
    XCTAssertEqual(removal.reason, .localRemoval)
    try a.approveBoardChange(removal)
    board.failAfterWrite = true
    await failure(.uncertain) { try await a.syncBoard(using: board) }
    try await a.syncBoard(using: board)
    try await b.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["edit", "delete"])
    XCTAssertEqual(b.work.first?.name, "Альфа")
    let notice = try review(b, 1)
    XCTAssertEqual(notice.reason, .remoteRemoval)
    try b.resolveBoardChange(notice, keepingLocal: true)
    try await b.syncBoard(using: board)
    XCTAssertEqual(b.work.count, 1)
    XCTAssertEqual(board.rows.count, 0)
  }

  func testHalfCompletedEditResumesWithMoveAndPreservesCivilDate() async throws {
    let board = TestBoard()
    let m = try board.connected()
    m.work[0].stage = .done
    m.work[0].due = "13 ноября 2029"
    m.work[0].who = "Анна"
    try m.approveBoardChange(review(m, 1))
    board.failAfterWrite = true
    await failure(.uncertain) { try await m.syncBoard(using: board) }
    let loaded = try JSONDecoder().decode(ProjectData.self, from: JSONEncoder().encode(ProjectData(m))).restore()
    try await loaded.syncBoard(using: board)
    XCTAssertEqual(board.actions, ["edit", "move"])
    XCTAssertEqual(board.rows[0].columnId, board.columns[2].id)
    XCTAssertEqual(board.rows[0].plannedDate, "2029-11-13")
    XCTAssertEqual(board.rows[0].metadata.assignee, "Анна")
    XCTAssertEqual(try loaded.constance?.reviews(for: loaded.work).count, 0)
  }

  func testDeniedKeychainExpiryStalePreviewAndDisconnectDuringReadAreSafe() async throws {
    let board = TestBoard()
    board.vaultDenied = true
    XCTAssertThrowsError(try board.connected())
    board.vaultDenied = false
    let m = try board.connected()
    m.work[0].due = TaskDeadline.none
    let stale = try review(m, 1)
    m.work[0].name = "Локальная правка"
    XCTAssertThrowsError(try m.approveBoardChange(stale))
    try m.approveBoardChange(review(m, 1))
    board.denied = true
    await failure(.permission) { try await m.syncBoard(using: board) }
    XCTAssertEqual(m.constance?.queued, 1)
    XCTAssertEqual(m.constance?.activity, ["К отправке · 1"])
    board.denied = false
    board.onRead = { do { try m.disconnectBoard() } catch { XCTFail("Ошибка отключения") } }
    await failure(.changed) { try await m.syncBoard(using: board) }
    XCTAssertNil(m.constance)
    XCTAssertEqual(m.work[0].name, "Локальная правка")
    XCTAssertEqual(board.actions, [])
    XCTAssertTrue(board.keys.isEmpty)
  }

  func testOverlappingClientsSeeAConflictAndDoNotSendTheSecondWrite() async throws {
    let api = TestBoard()
    let a = try api.connected(), b = try api.connected()
    a.work[0].name = "Первый"
    b.work[0].name = "Второй"
    try a.approveBoardChange(review(a, 1))
    try b.approveBoardChange(review(b, 1))
    let first = Task { try await a.syncBoard(using: api) }
    let second = Task { try await b.syncBoard(using: api) }
    try await first.value
    try await second.value
    XCTAssertEqual(api.actions, ["edit"])
    let all = try [a,b].compactMap { try $0.constance?.review(1, work: $0.work) }
    XCTAssertEqual(all.map(\.reason), [.conflict])
    XCTAssertNotEqual(all.first?.local?.title, all.first?.peer?.title)
  }

  func testProgressOnDiskPrecedesNetworkAndUnacknowledgedCreateCannotReplay() async throws {
    let api = TestBoard()
    let m = try api.connected()
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "Workspace.json")
    let host = Library(location: url, knowledge: api.knowledge)
    defer { host.pending?.cancel() }
    host.projects = [m]
    host.wire(m)
    m.high = 2
    m.work.append(.init(id: 2, name: "Доставка"))
    try m.approveBoardChange(review(m, 2))
    api.onWrite = {
      let snapshot = Library(location: url, knowledge: api.knowledge)
      XCTAssertEqual(snapshot.m.constance?.records[2]?.intent?.phase, .creating)
      snapshot.pending?.cancel()
    }
    api.failAfterWrite = true
    await failure(.uncertain) { try await m.syncBoard(using: api) }
    let late = api.rows.removeLast()
    await failure(.uncertain) { try await m.syncBoard(using: api) }
    XCTAssertEqual(api.actions, ["create"])
    XCTAssertEqual(try review(m,2).reason, .unknown)
    api.rows.append(late)
    try await m.syncBoard(using: api)
    XCTAssertEqual(api.actions, ["create"])
    XCTAssertEqual(m.work.count, 2)
  }

  func testChangedColumnsWrongProjectAndUntrustedInputCannotReachWrite() async throws {
    let board = TestBoard(), other = TestBoard()
    let m = try board.connected()
    m.work[0].name = "Мой текст"
    try m.approveBoardChange(review(m, 1))
    board.columns.removeFirst()
    await failure(.mapping) { try await m.syncBoard(using: board) }
    XCTAssertEqual(m.work[0].name, "Мой текст")
    XCTAssertTrue(board.actions.isEmpty)
    try m.disconnectBoard()
    XCTAssertThrowsError(try m.connectBoard(board.config(m), board: other.snapshot, key: "x"))
    XCTAssertTrue(board.keys.isEmpty)
    for raw in ["http://constance.test", "https://abc@constance.test", "https://x.test/?key=x",
                "https://x.test/#1", "file:///tmp/foo", "https://x.test/fake"] {
      XCTAssertThrowsError(try ConstanceEndpoint(raw))
    }
    for raw in ["https://example.org", "https://EXAMPLE.org/api/mcp", "https://example.org/api/mcp/mcp/"] {
      XCTAssertEqual(try ConstanceEndpoint(raw).url.absoluteString,"https://example.org/api/mcp/mcp")
    }
    XCTAssertThrowsError(try ConstanceMCP(endpoint: other.endpoint, key: "ab\nbad"))
    for raw in [#"{"jsonrpc":"2.0","id":"notme","result":{"content":[{"type":"text","text":"[]"}]}}"#,
                #"{"jsonrpc":"2.0","id":"me","result":{"isError":true,"content":[{"type":"text","text":"[]"}]}}"#] {
      XCTAssertThrowsError(try ConstanceMCP.decode(Data(raw.utf8), id: "me"))
    }
  }
}
