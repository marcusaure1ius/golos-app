import Foundation

/// No redirects or automatic model fallbacks. A dropped stream can have
/// incurred a charge, so never replay it or act on a partial plan.
final class AgentRedirectGuard: NSObject, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

struct OpenRouterPlanner {
  static let completionLimit = 900
  // One small question and schema, at most 12 KB of request bytes. Reserve
  // 16K input tokens including chat formatting and 900 generated tokens.
  // Rates are USD per million tokens. No per-request surcharge.
  static let reservationUSD = 0.04
  let key: @MainActor () throws -> String
  var server = ModelEndpoint.openRouter
  var session = ModelEndpoint.session

  static func body(_ input: AgentPlanInput, server: ModelEndpoint = .openRouter) throws -> Data {
    guard ModelEndpoint.validModel(input.model), !input.allowed.isEmpty, !input.question.clean.isEmpty, input.question.utf8.count <= 5000 else {
      throw AgentFailure.budget
    }
    let codes = input.options.map(\.code)
    guard !codes.isEmpty else { throw AgentFailure.restricted }
    let schema: [String: Any] = [
      "type": "object", "additionalProperties": false, "required": ["plan"],
      "properties": ["plan": ["type": "string", "enum": codes] as [String: Any]]
    ]
    var payload: [String: Any] = [
      "model": input.model, "stream": true, "temperature": 0, "max_tokens": completionLimit,
      "stream_options": ["include_usage": true],
      "messages": [["role": "system", "content": input.instruction], ["role": "user", "content": input.question]],
      "response_format": ["type": "json_schema",
                          "json_schema": ["name": "project_plan", "strict": true, "schema": schema] as [String: Any]] as [String: Any]
    ]
    if server == .openRouter {
      payload["provider"] = ["require_parameters": true, "allow_fallbacks": false,
                             "max_price": ["prompt": 2, "completion": 6, "request": 0]] as [String: Any]
    }
    let data = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
    guard data.count <= 12_000 else { throw AgentFailure.budget }
    return data
  }

  @MainActor func plan(_ input: AgentPlanInput, validate: @escaping @MainActor () async throws -> Void,
                       received: @escaping @MainActor () -> Void) async throws -> AgentCompletion {
    var req = URLRequest(url: server.completions, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
    req.httpMethod = "POST"
    req.httpBody = try Self.body(input, server: server)
    req.httpShouldHandleCookies = false
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    if server == .openRouter { req.setValue("Golos", forHTTPHeaderField: "X-Title") }
    try await validate()
    guard let secret = try? key() else { throw AgentFailure.noKey }
    do { req.setValue(try server.bearer(secret), forHTTPHeaderField: "Authorization") }
    catch { throw AgentFailure.noKey }
    try await validate()
    guard let latest = try? key(), secret.utf8.elementsEqual(latest.utf8) else { throw AgentFailure.expired }
    try Task.checkCancellation()
    let start = ContinuousClock.now
    do {
      let (bytes, response) = try await session.bytes(for: req, delegate: AgentRedirectGuard())
      defer { bytes.task.cancel() }
      guard let http = response as? HTTPURLResponse else { throw AgentFailure.interrupted }
      guard http.statusCode == 200 else { throw AgentFailure.http(http.statusCode) }
      var stream = AgentPlanStream()
      if http.mimeType == "application/json" {
        var data = Data()
        for try await byte in bytes {
          guard data.count < 524_288 else { throw AgentFailure.budget }
          data.append(byte)
        }
        let result = try stream.single(data)
        try await validate()
        received()
        return result
      }
      for try await line in bytes.lines {
        try Task.checkCancellation()
        let first = stream.content.isEmpty
        let elapsed = start.duration(to: .now)
        guard elapsed < .seconds(45) else { throw AgentFailure.timeout }
        if let result = try stream.accept(line, elapsedMS: elapsed.agentMS) {
          try await validate()
          return result
        }
        if first && !stream.content.isEmpty { received() }
      }
      throw AgentFailure.interrupted
    } catch let error as AgentFailure { throw error }
    catch is CancellationError { throw CancellationError() }
    catch let error as URLError where error.code == .timedOut { throw AgentFailure.timeout }
    catch {
      try Task.checkCancellation()
      throw AgentFailure.interrupted
    }
  }
}

extension Duration {
  var agentMS: Int { Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000) }
}

struct AgentPlanStream {
  private struct Frame: Decodable {
    struct Choice: Decodable {
      struct Delta: Decodable { let content: String? }
      let delta: Delta?
      let message: Delta?
      let finish_reason: String?
      let index: Int?
    }
    struct Usage: Decodable {
      let prompt_tokens: Int?
      let completion_tokens: Int?
      let cost: Double?
    }
    let choices: [Choice]
    let usage: Usage?
  }

  private(set) var content = ""
  private var usage = AgentUsage()
  private var stopped = false
  private var size = 0

  mutating func single(_ data: Data) throws -> AgentCompletion {
    try consume(data, elapsedMS: nil)
    guard stopped, !content.isEmpty else { throw AgentFailure.interrupted }
    return AgentCompletion(content: content, usage: usage)
  }

  mutating func accept(_ line: String, elapsedMS: Int) throws -> AgentCompletion? {
    size += line.utf8.count
    guard size <= 524_288 else { throw AgentFailure.budget }
    if line.isEmpty || line.hasPrefix(":") { return nil }
    guard line.hasPrefix("data:") else { throw AgentFailure.interrupted }
    let payload = String(line.dropFirst(5)).clean
    if payload == "[DONE]" {
      guard stopped, !content.isEmpty else { throw AgentFailure.interrupted }
      return AgentCompletion(content: content, usage: usage)
    }
    try consume(Data(payload.utf8), elapsedMS: elapsedMS)
    return nil
  }

  private mutating func consume(_ data: Data, elapsedMS: Int?) throws {
    guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any], raw["error"] == nil,
          let frame = try? JSONDecoder().decode(Frame.self, from: data), frame.choices.count <= 1,
          !frame.choices.isEmpty || frame.usage != nil else { throw AgentFailure.interrupted }
    if let choice = frame.choices.first {
      guard choice.index ?? 0 == 0 else { throw AgentFailure.interrupted }
      if let text = (elapsedMS == nil ? choice.message?.content : choice.delta?.content), !text.isEmpty {
        guard !stopped else { throw AgentFailure.interrupted }
        if content.isEmpty { usage.firstTokenMS = elapsedMS }
        content += text
        guard content.utf8.count <= 8192 else { throw AgentFailure.budget }
      }
      if let reason = choice.finish_reason {
        guard reason == "stop" else { throw AgentFailure.interrupted }
        stopped = true
      }
    }
    if let stats = frame.usage {
      guard (0...OpenRouterPlanner.reservationUSD).contains(stats.cost ?? 0),
            (0...16_000).contains(stats.prompt_tokens ?? 0),
            (0...OpenRouterPlanner.completionLimit).contains(stats.completion_tokens ?? 0)
      else { throw AgentFailure.budget }
      usage.inputTokens = stats.prompt_tokens
      usage.outputTokens = stats.completion_tokens
      usage.costUSD = stats.cost
    }
  }
}
