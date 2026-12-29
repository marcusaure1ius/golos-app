import Foundation

/// Streamable HTTP used by Constance. Stateless tool calls use the same
/// endpoint, headers and pinned protocol for JSON and event-stream responses.
@MainActor final class ConstanceMCP: ConstanceAPI {
  let endpoint: ConstanceEndpoint
  private let credential: String
  private let session: URLSession
  private static let version = "2025-06-18"

  init(endpoint: ConstanceEndpoint, key: String, session: URLSession = ModelEndpoint.session) throws {
    let value = key.clean
    guard (1...4096).contains(value.utf8.count),
          value.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else { throw ConstanceProblem.permission }
    self.endpoint = endpoint
    credential = value
    self.session = session
  }

  func environments() async throws -> [ConstanceEnvironment] {
    let list: [ConstanceEnvironment] = try await call("list_environments", [:])
    guard Set(list.map(\.id)).count == list.count, list.count <= 2000,
          list.allSatisfy({ !$0.name.clean.isEmpty && $0.name.count <= 1000 }) else { throw ConstanceProblem.invalid }
    return list
  }

  func board(_ id: UUID) async throws -> ConstanceBoard {
    // Include old completed cards. Absence from the regular 30-day view must
    // never be interpreted as a deletion.
    let board: ConstanceBoard = try await call("get_board", ["environmentId": id.wire, "includeArchived": true])
    try board.validate(id)
    return board
  }

  func create(_ value: ConstanceFields, column: UUID, marker: UUID) async throws -> ConstanceCard {
    _ = try value.checked()
    var args: [String:Any] = ["columnId": column.wire, "title": value.title, "description": value.description(marker: marker)]
    if let day = value.plannedDate { args["plannedDate"] = day }
    return try await call("create_task", args)
  }

  func edit(_ id: UUID, value: ConstanceFields, marker: UUID?) async throws -> ConstanceCard {
    _ = try value.checked()
    var args: [String:Any] = ["id": id.wire, "title": value.title, "description": value.description(marker: marker)]
    if let day = value.plannedDate { args["plannedDate"] = day } else { args["plannedDate"] = NSNull() }
    return try await call("update_task", args)
  }

  private struct Acknowledgment: Decodable { let success: Bool }

  func move(_ id: UUID, column: UUID, position: Int) async throws {
    let result: Acknowledgment = try await call("move_task", ["taskId": id.wire, "targetColumnId": column.wire,
                                                             "targetPosition": position])
    guard result.success else { throw ConstanceProblem.invalid }
  }

  func delete(_ id: UUID) async throws {
    let result: Acknowledgment = try await call("delete_task", ["id": id.wire])
    guard result.success else { throw ConstanceProblem.invalid }
  }

  private func call<T: Decodable>(_ name: String, _ args: [String:Any]) async throws -> T {
    try Task.checkCancellation()
    let id = UUID().uuidString
    let rpc: [String:Any] = ["jsonrpc":"2.0", "id":id, "method":"tools/call",
                             "params":["name":name, "arguments":args] as [String:Any]]
    var request = URLRequest(url: endpoint.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField:"Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField:"Accept")
    request.setValue("Bearer " + credential, forHTTPHeaderField:"Authorization")
    request.setValue(Self.version, forHTTPHeaderField:"MCP-Protocol-Version")
    request.httpBody = try JSONSerialization.data(withJSONObject: rpc)
    do {
      let (stream, response) = try await session.bytes(for: request, delegate: AgentRedirectGuard())
      defer { stream.task.cancel() }
      guard let http = response as? HTTPURLResponse, http.url == endpoint.url else { throw ConstanceProblem.invalid }
      switch http.statusCode {
      case 401, 403: throw ConstanceProblem.permission
      case 409, 412: throw ConstanceProblem.changed
      case 200: break
      case 429, 500...599: throw ConstanceProblem.unavailable
      default: throw ConstanceProblem.invalid
      }
      guard http.mimeType == "application/json" || http.mimeType == "text/event-stream" else {
        throw ConstanceProblem.invalid
      }
      let payload = try await Self.read(stream, eventStream: http.mimeType == "text/event-stream", id: id)
      guard let decoded = try? JSONDecoder().decode(T.self, from: payload) else { throw ConstanceProblem.invalid }
      return decoded
    } catch is CancellationError { throw CancellationError() }
      catch let error as ConstanceProblem { throw error }
      catch { throw ConstanceProblem.unavailable }
  }

  nonisolated static func read(_ stream: URLSession.AsyncBytes, eventStream: Bool, id: String) async throws -> Data {
    var data = Data()
    let limit = 16 * 1024 * 1024
    if eventStream {
      // Count bytes before buffering each line (including comments and
      // delimiters). An SSE event may span multiple data fields and packets.
      var line = Data()
      var count = 0
      var skipLF = false
      for try await byte in stream {
        count += 1
        guard count <= limit else { throw ConstanceProblem.invalid }
        if skipLF, byte == 10 { skipLF = false; continue }
        skipLF = byte == 13
        guard byte == 13 || byte == 10 else { line.append(byte); continue }
        if line.isEmpty {
          if !data.isEmpty, let value = try decode(data, id: id) { return value }
          data.removeAll(keepingCapacity: true)
        } else if line.starts(with: "data:".utf8) {
          if !data.isEmpty { data.append(10) }
          let bytes = line.dropFirst(5)
          data.append(contentsOf: bytes.dropFirst(bytes.first == 32 ? 1 : 0))
        }
        line.removeAll(keepingCapacity: true)
      }
    } else {
      for try await byte in stream {
        guard data.count < limit else { throw ConstanceProblem.invalid }
        data.append(byte)
      }
      if let value = try decode(data, id: id) { return value }
    }
    throw ConstanceProblem.invalid
  }

  nonisolated static func decode(_ data: Data, id: String) throws -> Data? {
    guard let response = try? JSONSerialization.jsonObject(with: data) as? [String:Any],
          response["jsonrpc"] as? String == "2.0" else { throw ConstanceProblem.invalid }
    if response["id"] == nil, let method = response["method"] as? String,
       method.hasPrefix("notifications/") { return nil }
    guard response["id"] as? String == id, response["error"] == nil,
          let result = response["result"] as? [String:Any],
          result["isError"] == nil || (result["isError"] as? Bool == false &&
            CFGetTypeID(result["isError"] as CFTypeRef) == CFBooleanGetTypeID()),
          let contents = result["content"] as? [[String:Any]], contents.count == 1,
          contents[0]["type"] as? String == "text",
          let text = contents[0]["text"] as? String else { throw ConstanceProblem.invalid }
    return Data(text.utf8)
  }
}

private extension UUID { var wire: String { uuidString.lowercased() } }
