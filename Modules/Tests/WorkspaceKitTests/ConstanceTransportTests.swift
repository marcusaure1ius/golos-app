import Foundation
import XCTest
@testable import WorkspaceKit

/// Only the transport is stubbed. Requests, serialization, status handling,
/// streaming and domain validation run through the production MCP client.
private final class ConstanceWire: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  private func requestBody() throws -> Data {
    if let data = request.httpBody { return data }
    let stream = try XCTUnwrap(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
      let n = stream.read(&buffer, maxLength: buffer.count)
      if n == 0 { return data }
      guard n > 0, data.count < 8192 else { throw URLError(.badURL) }
      data.append(buffer, count: n)
    }
  }

  override func startLoading() {
    do {
      let url = try XCTUnwrap(request.url)
      XCTAssertEqual(url.path, "/api/mcp/mcp")
      XCTAssertNil(url.query)
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-key")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
      XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-06-18")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
      let body = try requestBody()
      XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("synthetic-key"))
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String:Any])
      XCTAssertEqual(json["method"] as? String, "tools/call")
      let params = try XCTUnwrap(json["params"] as? [String:Any])
      XCTAssertEqual(json["jsonrpc"] as? String, "2.0")
      let id = try XCTUnwrap(json["id"] as? String)
      let kind = try XCTUnwrap(url.host?.components(separatedBy: ".").first)
      let code = Int(kind) ?? 200
      let sse = kind == "sse"
      let content = sse ? "text/event-stream" : kind == "html" ? "text/html" : "application/json"
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
        headerFields: ["Content-Type": content + "; charset=utf-8"]))
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      let project = #"{"id":"9124350a-a8d7-4753-891b-5dfa1ef45d4a","name":"Решения"}"#
      // Derive the expected tool from the chosen URL, never from the
      // outgoing JSON. Check the entire payload (including omissions).
      let env = "9124350a-a8d7-4753-891b-5dfa1ef45d4a"
      let column = "dadeee5a-beb2-4f83-8d0f-7ebaa1e1bdff"
      let task = "f077eb81-306f-41b8-9d93-8c0f6105cfb3"
      let token = "df755c00-399c-4eb9-b99b-9908353dc554"
      let card = #"{"id":"\#(task)","columnId":"\#(column)","title":"Открытие","updatedAt":"2026-11-03T18:02:01Z"}"#
      let name: String, arguments: [String:Any], payload: String
      switch kind {
      case "board":
        name = "get_board"
        arguments = ["environmentId": env, "includeArchived": true]
        payload = #"{"environment":\#(project),"columns":[{"id":"\#(column)","title":"План","position":0,"environmentId":"\#(env)"}],"tasks":[\#(card)]}"#
      case "create":
        name = "create_task"
        arguments = ["columnId":column,"title":"Открытие","description":"Свет\n\nИсполнитель (Голос) · Юля\n[Голос · \(token)]",
                     "plannedDate":"2028-02-29"]
        payload = card
      case "edit":
        name = "update_task"
        arguments = ["id":task,"title":"Открытие","description":"Свет","plannedDate":NSNull()]
        payload = card
      case "move", "nomove":
        name = "move_task"
        arguments = ["taskId":task, "targetColumnId":column, "targetPosition":3]
        payload = kind == "move" ? #"{"success":true}"# : #"{"success":false}"#
      case "delete", "nodelete":
        name = "delete_task"
        arguments = ["id":task]
        payload = kind == "delete" ? #"{"success":true}"# : #"{"success":false}"#
      default:
        name = "list_environments"
        arguments = [:]
        payload = kind == "duplicate" ? "[\(project),\(project)]" : "[\(project)]"
      }
      let expected: [String:Any] = ["name": name, "arguments": arguments]
      if kind == "create" {
        XCTAssertEqual(params["name"] as? String, "create_task", "Неверная команда Constance при создании задачи")
      }
      XCTAssertEqual(try JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]),
                     try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]), kind)
      var result: [String:Any] = ["content": [["type":"text","text":payload]]]
      if kind == "badflag" { result["isError"] = 0 }
      var reply: [String:Any] = ["jsonrpc":"2.0","id":kind == "stale" ? "other" : id, "result":result]
      if kind == "error" { reply["error"] = ["code":-32603,"message":"synthetic-key"] as [String:Any] }
      let data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
      if sse {
        let events = ": ping\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n"
          + "event: message\r\ndata: {\r\ndata: " + String(decoding: data.dropFirst(), as: UTF8.self) + "\r\n\r\n"
        for byte in events.utf8 { client?.urlProtocol(self, didLoad: Data([byte])) }
      } else {
        client?.urlProtocol(self, didLoad: data)
      }
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }
}

@MainActor final class ConstanceTransportTests: XCTestCase {
  private func read(_ host: String) async throws -> [ConstanceEnvironment] {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConstanceWire.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let transport = try ConstanceMCP(endpoint: ConstanceEndpoint("https://\(host).invalid"),
                                     key: "synthetic-key", session: session)
    return try await transport.environments()
  }

  func testBothJSONAndFragmentedSSECarryTheAuthenticatedCallAndPreserveUnicode() async throws {
    for host in ["json", "sse"] {
      let rows = try await read(host)
      XCTAssertEqual(rows.map(\.name), ["Решения"], host)
      XCTAssertEqual(rows.map(\.id.uuidString), ["9124350A-A8D7-4753-891B-5DFA1EF45D4A"])
    }
  }

  func testStaleWindowCannotRestoreOrEvenBrieflyRewriteARevokedCredential() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "workspace.json")
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ConstanceWire.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let board = TestBoard(environmentID: try XCTUnwrap(UUID(uuidString: "9124350a-a8d7-4753-891b-5dfa1ef45d4a")))
    let m = Model.empty(name: "Орбита")
    m.knowledge = board.knowledge
    let config = ConstanceConfig(project: m.uid, endpoint: try ConstanceEndpoint("https://board.invalid"),
                                 environment: board.environment, mapping: .init(board.columns))
    try m.connectBoard(config, board: board.snapshot, key: "old-test-value")
    let first = Library(location: url, knowledge: board.knowledge)
    defer { first.pending?.cancel() }
    first.projects = [m]
    first.wire(m)
    XCTAssertTrue(first.persist())
    let second = Library(location: url, knowledge: board.knowledge)
    defer { second.pending?.cancel() }
    let old = try XCTUnwrap(second.projects.first { $0.uid == m.uid })
    try await m.updateBoardKey("synthetic-key", checked: config, session: session)
    XCTAssertEqual(board.keys[config.account], Data("synthetic-key".utf8))
    try m.disconnectBoard()
    XCTAssertTrue(board.keys.isEmpty)
    let writes = board.vaultWrites
    do {
      try await old.updateBoardKey("synthetic-key", checked: config, session: session)
      XCTFail("Окно со старой версией проекта восстановило подключение")
    } catch { XCTAssertEqual(error as? ConstanceProblem, .changed) }
    XCTAssertEqual(board.vaultWrites, writes, "Устаревшее окно записало ключ после отзыва")
    XCTAssertTrue(board.keys.isEmpty)
    let restarted = Library(location: url, knowledge: board.knowledge)
    defer { restarted.pending?.cancel() }
    XCTAssertEqual(restarted.m.uid, m.uid)
    XCTAssertNil(restarted.m.constance)
  }

  func testBoardCreateUpdateMoveAndDeleteFollowTheSixToolContract() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ConstanceWire.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    func api(_ kind: String) throws -> ConstanceMCP {
      try ConstanceMCP(endpoint: ConstanceEndpoint("https://\(kind).invalid"), key: "synthetic-key", session: session)
    }
    let env = try XCTUnwrap(UUID(uuidString: "9124350A-A8D7-4753-891B-5DFA1EF45D4A"))
    let column = try XCTUnwrap(UUID(uuidString: "DADEEE5A-BEB2-4F83-8D0F-7EBAA1E1BDFF"))
    let task = try XCTUnwrap(UUID(uuidString: "F077EB81-306F-41B8-9D93-8C0F6105CFB3"))
    let marker = try XCTUnwrap(UUID(uuidString: "DF755C00-399C-4EB9-B99B-9908353DC554"))
    let snapshot = try await api("board").board(env)
    XCTAssertEqual(snapshot.tasks.map(\.id), [task])
    var fields = ConstanceFields(title: "Открытие", note: "Свет", stage: .planned, assignee: "Юля", plannedDate: "2028-02-29")
    let card = try await api("create").create(fields, column: column, marker: marker)
    XCTAssertEqual(card.id, task)
    fields.plannedDate = nil
    fields.assignee = ConstanceFields.unassigned
    let updated = try await api("edit").edit(task, value: fields, marker: nil)
    XCTAssertEqual(updated.columnId, column)
    try await api("move").move(task, column: column, position: 3)
    try await api("delete").delete(task)
    do { try await api("nomove").move(task, column: column, position: 3); XCTFail("Ложное подтверждение переноса") }
    catch { XCTAssertEqual(error as? ConstanceProblem, .invalid) }
    do { try await api("nodelete").delete(task); XCTFail("Ложное подтверждение удаления") }
    catch { XCTAssertEqual(error as? ConstanceProblem, .invalid) }
  }

  func testRejectStaleMalformedAndUnexpectedRepliesEvenWithValidPayload() async {
    for host in ["stale", "html", "badflag", "duplicate", "error", "302"] {
      do { _ = try await read(host); XCTFail("Accepted \(host)") }
      catch {
        XCTAssertEqual(error as? ConstanceProblem, .invalid, host)
        XCTAssertFalse(error.localizedDescription.contains("synthetic-key"))
      }
    }
  }

  func testMapAuthenticationConflictAndTransientErrorsIndependently() async {
    for (host, expected) in ["401": ConstanceProblem.permission, "403": .permission,
                              "409": .changed, "412": .changed, "429": .unavailable, "503": .unavailable] {
      do { _ = try await read(host); XCTFail("Accepted \(host)") }
      catch { XCTAssertEqual(error as? ConstanceProblem, expected, host) }
    }
  }
}
