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
      XCTAssertEqual(params["name"] as? String, "list_environments")
      XCTAssertEqual((params["arguments"] as? [String:Any])?.count, 0)
      let id = try XCTUnwrap(json["id"] as? String)
      let kind = try XCTUnwrap(url.host?.components(separatedBy: ".").first)
      let code = Int(kind) ?? 200
      let sse = kind == "sse"
      let content = sse ? "text/event-stream" : kind == "html" ? "text/html" : "application/json"
      let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
        headerFields: ["Content-Type": content + "; charset=utf-8"]))
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      let project = #"{"id":"9124350a-a8d7-4753-891b-5dfa1ef45d4a","name":"Решения"}"#
      let payload = kind == "duplicate" ? "[\(project),\(project)]" : "[\(project)]"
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
