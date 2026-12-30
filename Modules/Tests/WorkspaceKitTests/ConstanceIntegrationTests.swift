import Foundation
import XCTest
@testable import WorkspaceKit

/// The opt-in run uses a random loopback port plus the isolated fixture key.
/// Ordinary CI exercises the state machine and MCP transport independently.
@MainActor final class ConstanceIntegrationTests: XCTestCase {
  func testRealBoardRoundTrip() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let port = env["GOLOS_TEST_CONSTANCE_PORT"], let key = env["GOLOS_TEST_CONSTANCE_KEY"] else {
      throw XCTSkip("Нужен локальный стенд Scripts/test-constance-local.sh")
    }
    guard key.hasPrefix("fixture-"), UInt16(port) != nil else { return XCTFail("Нужен тестовый сервер") }
    let endpoint = try ConstanceEndpoint("http://127.0.0.1:" + port)
    let api = try ConstanceMCP(endpoint: endpoint, key: key)
    let expected = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    let choices = try await api.environments()
    XCTAssertEqual(choices.count, 2)
    XCTAssertEqual(Set(choices.map(\.name)), ["Основная"])
    let board = try await api.board(expected)
    XCTAssertEqual(board.tasks.map(\.title), ["Давняя проверка"])
    let mapping = ConstanceMap(board.columns)
    let start = try XCTUnwrap(mapping.outbound[.planned])
    let end = try XCTUnwrap(mapping.outbound[.done])
    let marker = UUID()
    var fields = ConstanceFields(title: "Репетиция", note: "План зала", stage: .planned,
                                 assignee: "Оля", plannedDate: "2028-02-29")
    let card = try await api.create(fields, column: start, marker: marker)
    XCTAssertEqual(try card.value(mapping), fields)
    XCTAssertEqual(card.metadata.marker, marker)
    fields.plannedDate = nil
    fields.assignee = "Света"
    let changed = try await api.edit(card.id, value: fields, marker: marker)
    XCTAssertNil(changed.plannedDate)
    try await api.move(card.id, column: end, position: 0)
    let after = try await api.board(expected)
    let moved = try XCTUnwrap(after.tasks.first { $0.id == card.id })
    XCTAssertEqual(moved.columnId, end)
    XCTAssertNotNil(moved.completedAt)
    XCTAssertEqual(moved.metadata.assignee, "Света")
    try await api.delete(card.id)
    let final = try await api.board(expected)
    XCTAssertEqual(final.tasks.map(\.id), board.tasks.map(\.id))

    // Exercise the same model, review and persisted replica as the UI.
    // The only in-memory dependency is the credential store for this process.
    var keys = [String: Data]()
    let store = WorkspaceConstance(read: { keys[$0] }, write: { keys[$1] = $0 })
    @MainActor func client() throws -> Model {
      let model = Model.empty(name: "Школьная сцена")
      model.knowledge = WorkspaceKnowledge(read: { _,_ in [] }, lookup: { _,_ in .init(entries: []) },
        extract: { _ in [] }, constance: store, enqueue: { _,_ in })
      try model.connectBoard(.init(project: model.uid, endpoint: endpoint, environment: board.environment, mapping: mapping),
                             board: final, key: key)
      return model
    }
    let first = try client(), second = try client()
    first.work.append(Work(id: 2, name: "Пригласить гостей", who: "Анна", prefix: "T"))
    first.high = 2
    try first.approveBoardChange(XCTUnwrap(try first.constance?.review(2, work: first.work)))
    try await first.syncBoard(using: first.boardAPI())
    try await second.syncBoard(using: second.boardAPI())
    try await second.syncBoard(using: second.boardAPI())
    XCTAssertEqual(second.work.count, 2)
    XCTAssertEqual(first.constance?.records[2]?.remoteID, second.constance?.records[2]?.remoteID)
    first.work[1].stage = .doing
    first.work[1].due = "18 августа 2029"
    first.work[1].who = "Илья"
    second.work[1].name = "Добавить билеты"
    try first.approveBoardChange(XCTUnwrap(try first.constance?.review(2, work: first.work)))
    try second.approveBoardChange(XCTUnwrap(try second.constance?.review(2, work: second.work)))
    try await first.syncBoard(using: first.boardAPI())
    await second.syncNow()
    XCTAssertNil(second.syncError)
    let dispute = try XCTUnwrap(try second.constance?.review(2, work: second.work))
    XCTAssertEqual(dispute.reason, .conflict)
    XCTAssertEqual(dispute.peer?.assignee, "Илья")
    XCTAssertEqual(dispute.peer?.plannedDate, "2029-08-18")
    XCTAssertEqual(dispute.peer?.stage, .doing)
    XCTAssertEqual(dispute.local?.title, "Добавить билеты")
    try second.resolveBoardChange(dispute, keepingLocal: false)
    XCTAssertEqual(second.work[1].name, "Пригласить гостей")
    XCTAssertEqual(try second.constance?.reviews(for: second.work).count, 0)
    XCTAssertFalse(second.syncMessage?.contains("Требуют внимания") == true,
                   "После принятия версии доски сохранился счётчик уже закрытого конфликта")
    second.eraseTask(2)
    try second.approveBoardChange(XCTUnwrap(try second.constance?.review(2, work: second.work)))
    try await second.syncBoard(using: second.boardAPI())
    try await first.syncBoard(using: first.boardAPI())
    XCTAssertEqual(first.work.count, 2)
    XCTAssertEqual(try first.constance?.review(2, work: first.work)?.reason, .remoteRemoval)
    // The Mac-only option is reversible. Neither opting out nor rejoining
    // sends a write without a fresh approval, even across a restart.
    let missing = try XCTUnwrap(try first.constance?.review(2, work: first.work))
    try first.resolveBoardChange(missing, keepingLocal: true)
    first.work[1].name = "Резерв сцены"
    try await first.syncBoard(using: first.boardAPI())
    let config = try XCTUnwrap(first.constance?.config)
    try first.resumeBoardTask(first.work[1], on: config)
    try await first.syncBoard(using: first.boardAPI())
    let beforeRestore = try await api.board(expected)
    XCTAssertEqual(beforeRestore.tasks.map(\.id), board.tasks.map(\.id))
    let restore = try XCTUnwrap(try first.constance?.review(2, work: first.work))
    try first.approveBoardChange(restore)
    do {
      try await first.syncBoard(using: first.boardAPI())
      XCTFail("Стенд должен оборвать соединение после записи карточки")
    } catch { XCTAssertEqual(error as? ConstanceProblem, .uncertain) }
    let waiting = try XCTUnwrap(try first.constance?.review(2, work: first.work))
    XCTAssertEqual(waiting.reason, .unknown)
    try first.resolveBoardChange(waiting, keepingLocal: true)
    let data = try JSONEncoder().encode(ProjectData(first))
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(key))
    let resumed = try JSONDecoder().decode(ProjectData.self, from: data).restore()
    resumed.knowledge = first.knowledge
    let received = try await api.board(expected)
    let savedID = try XCTUnwrap(received.tasks.first { $0.title == "Резерв сцены" }?.id)
    XCTAssertEqual(received.tasks.count, 2)
    // Simulate an edit by another user while this client is offline. The
    // original server ID has been deleted and the new marker is gone.
    var external = try XCTUnwrap(received.tasks.first { $0.id == savedID }).value(mapping)
    external.note = "Правка на доске"
    let unmarked = try await api.edit(savedID, value: external, marker: nil)
    XCTAssertNil(unmarked.metadata.marker)
    try await resumed.syncBoard(using: resumed.boardAPI())
    XCTAssertEqual(resumed.work.map(\.id), [1, 2])
    try resumed.resumeBoardTask(resumed.work[1], on: config)
    try await resumed.syncBoard(using: resumed.boardAPI(), sendApproved: false)
    let pending = try XCTUnwrap(try resumed.constance?.review(2, work: resumed.work))
    XCTAssertEqual(pending.matches?.map(\.id), [savedID])
    try resumed.linkBoardCard(XCTUnwrap(pending.matches?.first), to: pending)
    let editedPeer = try XCTUnwrap(try resumed.constance?.review(2, work: resumed.work))
    XCTAssertEqual(editedPeer.reason, .conflict)
    XCTAssertEqual(editedPeer.peer?.note, "Правка на доске")
    try resumed.resolveBoardChange(editedPeer, keepingLocal: false)
    for _ in 1...2 {
      try await resumed.syncBoard(using: resumed.boardAPI())
      try await second.syncBoard(using: second.boardAPI())
    }
    XCTAssertNil(try resumed.constance?.review(2, work: resumed.work))
    XCTAssertEqual(resumed.constance?.records[2]?.remoteID, savedID)
    XCTAssertEqual(second.work.filter { $0.name == "Резерв сцены" }.count, 1)
    let afterRestore = try await api.board(expected)
    XCTAssertEqual(afterRestore.tasks.filter { $0.title == "Резерв сцены" }.map(\.id), [savedID])
    resumed.eraseTask(2)
    try resumed.approveBoardChange(XCTUnwrap(try resumed.constance?.review(2, work: resumed.work)))
    try await resumed.syncBoard(using: resumed.boardAPI())
    try resumed.disconnectBoard()
    try second.disconnectBoard()
    XCTAssertTrue(keys.isEmpty)

    // Two windows share one file and vault. Successful authentication must
    // not let the outdated window restore a key after a deliberate unlink.
    let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let url = tmp.appending(path: "workspace.json")
    let original = try client()
    let firstWindow = Library(location: url, knowledge: original.knowledge)
    defer { firstWindow.pending?.cancel() }
    firstWindow.projects = [original]
    firstWindow.wire(original)
    XCTAssertTrue(firstWindow.persist())
    let secondWindow = Library(location: url, knowledge: original.knowledge)
    defer { secondWindow.pending?.cancel() }
    let old = try XCTUnwrap(secondWindow.projects.first { $0.uid == original.uid })
    let oldConfig = try XCTUnwrap(old.constance?.config)
    try await original.updateBoardKey(key, checked: oldConfig)
    try original.disconnectBoard()
    XCTAssertTrue(keys.isEmpty)
    do {
      try await old.updateBoardKey(key, checked: oldConfig)
      XCTFail("Устаревшее окно восстановило отключённый ключ")
    } catch { XCTAssertEqual(error as? ConstanceProblem, .changed) }
    XCTAssertTrue(keys.isEmpty)
    XCTAssertTrue(secondWindow.blocked)
    let verified = try await api.board(expected)
    XCTAssertEqual(verified.tasks.map(\.id), board.tasks.map(\.id))
    do {
      _ = try await ConstanceMCP(endpoint: endpoint, key: "fixture-expired").board(expected)
      XCTFail("Сервис принял неверный ключ")
    } catch { XCTAssertEqual(error as? ConstanceProblem, .permission) }
  }
}
