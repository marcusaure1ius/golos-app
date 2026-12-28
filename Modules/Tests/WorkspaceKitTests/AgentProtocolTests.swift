import Foundation
import XCTest
@testable import WorkspaceKit

final class AgentProtocolTests: XCTestCase {
  func testStreamBoundsBytesBeforeAnyLineBreak() throws {
    var wire = AgentWire()
    for _ in 0..<AgentWire.limit { _ = try wire.line(65) }
    XCTAssertThrowsError(try wire.line(65)) { XCTAssertEqual($0 as? AgentFailure, .budget) }
    var stream = AgentWire()
    let events = try "data: Привет\r\n\n".utf8.compactMap { try stream.line($0) }
    XCTAssertEqual(events, ["data: Привет", "", ""])
    _ = try stream.line(255)
    XCTAssertThrowsError(try stream.line(10))
  }

  func testEndpointCannotLeakCredentialsToOtherOrigins() throws {
    for address in ["http://example.org/v1","http://localhost.example.org","http://127.0.0.1.example.org",
                    "http://127.0.0.1@wrong.invalid", "http://[::1]@wrong.invalid/v1", "https://a:b@example.org",
                    "https://user@example.org", "https://example.org/?key=synthetic", "https://example.org/#x",
                    "https://test.org/../v1", "https://test.org/%2e%2e", "https://test.org:65537",
                    "http://0.0.0.0/v1", "file:///tmp/test", "", "blob:hello"] {
      XCTAssertThrowsError(try ModelEndpoint(address), address)
      XCTAssertThrowsError(try JSONDecoder().decode(ModelEndpoint.self, from: JSONEncoder().encode(address)), address)
    }
    let endpoint = try ModelEndpoint("https://EXAMPLE.ORG:443/gateway/v1/chat/completions/")
    XCTAssertEqual(endpoint.models.absoluteString, "https://example.org/gateway/v1/models")
    XCTAssertEqual(try ModelEndpoint(endpoint.models.absoluteString), endpoint)
    XCTAssertEqual(try ModelEndpoint("https://openrouter.ai/api/v1"), .openRouter)
    XCTAssertThrowsError(try endpoint.bearer(""))
    XCTAssertThrowsError(try endpoint.bearer("key\nother"))
    XCTAssertEqual(try endpoint.bearer(" test "), "Bearer test")
    for url in ["http://127.0.0.1:18771","http://localhost:5500","http://[::1]:7878"] {
      let value = try ModelEndpoint(url)
      XCTAssertNil(try value.bearer(""))
      XCTAssertEqual(value.models.path, "/v1/models")
    }
    XCTAssertThrowsError(try ModelEndpoint.decodeModels(Data("{}".utf8), excluding: "unused"))
    let raw = #"{"data":[{"id":"z"},{"id":"a"},{"id":"a"},{"id":"y\n"},{"id":"contains-key"}]}"#
    let list = try ModelEndpoint.decodeModels(Data(raw.utf8), excluding: "key")
    XCTAssertEqual(list, ["a","z"])
  }

  func testOnlyAllowedStepsAreAdvertisedAndExecuted() throws {
    let input = AgentPlanInput(question: "Найди условия договора", model: "synthetic",
                               allowed: [.searchSources,.readDocument], attached: true)
    let request = try OpenRouterPlanner.body(input)
    let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request) as? [String: Any])
    XCTAssertNotNil(body["provider"])
    XCTAssertEqual(body["max_tokens"] as? Int, OpenRouterPlanner.completionLimit)
    let direct = try OpenRouterPlanner.body(input, server: .init("https://API.OPENAI.COM:443/v1/chat/completions"))
    let openAI = try XCTUnwrap(try JSONSerialization.jsonObject(with: direct) as? [String: Any])
    XCTAssertEqual(openAI["max_completion_tokens"] as? Int, OpenRouterPlanner.completionLimit)
    for key in ["max_tokens", "temperature", "provider"] { XCTAssertNil(openAI[key]) }
    let custom = try OpenRouterPlanner.body(input, server: .init("https://example.test/v1"))
    let compatible = try XCTUnwrap(try JSONSerialization.jsonObject(with: custom) as? [String: Any])
    XCTAssertEqual(compatible["max_tokens"] as? Int, OpenRouterPlanner.completionLimit)
    XCTAssertEqual(compatible["temperature"] as? Int, 0)
    XCTAssertNil(compatible["max_completion_tokens"])
    let text = String(decoding: custom, as: UTF8.self)
    XCTAssertFalse(text.contains("provider"))
    XCTAssertFalse(text.contains("create_task"))
    XCTAssertFalse(text.contains("list_tasks"))
    XCTAssertFalse(text.contains("save_memory"))
    XCTAssertEqual(try input.decode(#"{"plan":"search_sources"}"#),
                   [AgentStep(.searchSources)])
    for plan in [
      #"{"plan":"read_document.id"}"#,
      #"{"plan":"read_document+read_document"}"#,
      #"{"plan":"search_sources.другой проект"}"#,
      #"{"steps":[{"tool":"search_sources","argument":"условия","project":"other"}]}"#,
      #"{"plan":"delete_project"}"#,
      #"{"plan":"create_task"}"#,
      #"{"steps":[{"tool":"read_document","argument":false}]}"#,
      #"{"steps":[{"tool":"read_document","argument":""}],"data":"added"}"#,
      #"{"plan":""}"#, "not a plan"
    ] { XCTAssertThrowsError(try input.decode(plan)) }
    XCTAssertThrowsError(try input.validate(Array(repeating: .init(.readDocument), count: 8)))
    let huge = AgentPlanInput(question: String(repeating: "я", count: 3000), model: "synthetic",
                              allowed: [.readDocument], attached: true)
    XCTAssertThrowsError(try OpenRouterPlanner.body(huge))
  }

  func testInterruptedStreamNeverCompletesOrReplaysPartialContent() throws {
    let delta = #"data: {"choices":[{"delta":{"content":"abc"},"index":0}]}"#
    let stop = #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    let done = "data: [DONE]"
    for invalid in [done, #"data: {"choices":[]}"#, #"data: {"error":{"message":"sensitive"}}"#,
                    #"data: {"choices":[{"finish_reason":"length"}]}"#, "offline"] {
      var stream = AgentPlanStream()
      XCTAssertNil(try stream.accept(delta, elapsedMS: 4))
      XCTAssertThrowsError(try stream.accept(invalid, elapsedMS: 8)) { error in
        XCTAssertFalse(error.localizedDescription.contains("sensitive"))
      }
    }
    var stream = AgentPlanStream()
    XCTAssertNil(try stream.accept(": keep-alive", elapsedMS: 1))
    XCTAssertNil(try stream.accept(delta, elapsedMS: 7))
    XCTAssertNil(try stream.accept(stop, elapsedMS: 9))
    let usage = #"data: {"choices":[],"usage":{"prompt_tokens":11,"completion_tokens":5}}"#
    XCTAssertNil(try stream.accept(usage, elapsedMS: 12))
    let completed = try XCTUnwrap(stream.accept(done, elapsedMS: 14))
    XCTAssertEqual(completed.usage.firstTokenMS, 7)
    XCTAssertEqual(completed.usage.inputTokens, 11)
    XCTAssertNil(completed.usage.costUSD)
    var costly = AgentPlanStream()
    let expense = #"data: {"choices":[],"usage":{"cost":1}}"#
    XCTAssertThrowsError(try costly.accept(expense, elapsedMS: 10))
    var compatible = AgentPlanStream(server: try ModelEndpoint("https://models.example.test/v1"))
    XCTAssertNoThrow(try compatible.accept(expense, elapsedMS: 10))
    XCTAssertThrowsError(try compatible.accept(#"data: {"choices":[],"usage":{"cost":-1}}"#, elapsedMS: 10))
    var plain = AgentPlanStream()
    let result = try plain.single(Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#.utf8))
    XCTAssertEqual(result.content, "ok")
    XCTAssertNil(result.usage.firstTokenMS)
  }

  func testPartialComparisonIsNeitherOfferedNorExecuted() throws {
    for (count, question) in [
      (3, "Какие поручения забыли после трёх последних встреч?"),
      (2, "Сравни задачи и договорённости за последние две встречи"),
      (1, "Сверь задачи с последней встречей")
    ] {
      let request = AgentPlanInput(question: question, model: "test",
                                  allowed: [.listMeetings, .listTasks, .readTranscript, .compareTasks], attached: false)
      XCTAssertEqual(request.options.map(\.code), ["list_meetings.\(count)+read_transcript+list_tasks.all+compare_tasks"])
      XCTAssertThrowsError(try request.decode(#"{"plan":"list_meetings.3+read_transcript"}"#))
    }
  }

  func testAnExplicitMemoryRequestCannotSilentlyBecomeJustReading() throws {
    let input = AgentPlanInput(question: "Запомни договорённость из файла", model: "stub",
                               allowed: [.readDocument, .searchSources, .saveMemory], attached: true)
    XCTAssertEqual(input.options.map(\.code), ["read_document+save_memory"])
    XCTAssertThrowsError(try input.decode(#"{"plan":"read_document"}"#))
  }
}
