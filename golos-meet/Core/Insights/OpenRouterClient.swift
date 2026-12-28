// golos-meet/Core/Insights/OpenRouterClient.swift
import Foundation
import WorkspaceKit

/// A project permits POSTing the selected context only to the configured
/// endpoint. Never replay the request body or credentials on a redirect.
private nonisolated final class RejectModelRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

nonisolated struct OpenRouterClient: Sendable {
    static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let attribution = ["HTTP-Referer": "https://golos-meet.local", "X-Title": "golos-meet"]
    static let maxAttempts = 4

    private static let privateSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private let readKey: @Sendable () async throws -> String
    let session: URLSession
    let server: ModelEndpoint

    init(apiKey: String, session: URLSession? = nil) {
        self.init(session: session, readKey: { apiKey })
    }

    init(session: URLSession? = nil, server: ModelEndpoint = .openRouter, readKey: @escaping @Sendable () async throws -> String) {
        self.server = server
        self.readKey = readKey
        self.session = session ?? Self.privateSession
    }

    /// Один не-стриминговый chat-completions. Возвращает content ассистента.
    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
        try await complete(model: model, messages: messages, responseFormat: responseFormat, beforeSending: {})
    }

    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?,
                              beforeSending: @escaping @Sendable () async throws -> Void) async throws -> String {
        try Task.checkCancellation()
        let apiKey = try await readKey()
        do { _ = try server.bearer(apiKey) } catch { throw LLMError.noAPIKey }
        let body = try buildBody(model: model, messages: messages, responseFormat: responseFormat)

        var lastError: Error = LLMError.emptyResponse
        for attempt in 1...Self.maxAttempts {
            try Task.checkCancellation()
            // Outside the retry catch: a rejected egress gate must never retry.
            try await beforeSending()
            try Task.checkCancellation()
            // The access check can suspend for SQLite and file I/O. Revalidate
            // the approved account after it, including on the first attempt.
            let latest = try await readKey()
            try Task.checkCancellation()
            guard latest.utf8.elementsEqual(apiKey.utf8) else { throw LLMError.noAPIKey }
            do {
                let content = try await send(body: body, apiKey: apiKey)
                try Task.checkCancellation()
                return content
            } catch is CancellationError { throw CancellationError() }
            catch let LLMError.http(status, _) {
                let failure = LLMError.http(status: status, body: "")
                guard status == 429 || (500..<600).contains(status) else { throw failure }
                lastError = failure
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                guard [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                       .networkConnectionLost].contains(error.code) else { throw error }
                lastError = error
            } catch {
                // A 2xx with a malformed payload may already be billable.
                throw error
            }
            if attempt < Self.maxAttempts {
                let backoff = min(30.0, pow(2.0, Double(attempt - 1))) + Double.random(in: 0...0.5)
                try await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
        throw lastError
    }

    private nonisolated func buildBody(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) throws -> Data {
        // Сборка вручную, чтобы класть только не-nil поля (как _build_payload в jurai).
        var dict: [String: Any] = [
            "model": model,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
        ]
        if let rf = responseFormat {
            let data = try JSONEncoder().encode(rf)
            dict["response_format"] = try JSONSerialization.jsonObject(with: data)
        }
        return try JSONSerialization.data(withJSONObject: dict)
    }

    private nonisolated func send(body: Data, apiKey: String) async throws -> String {
        var req = URLRequest(url: server.completions, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpShouldHandleCookies = false
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 120
        req.setValue(try server.bearer(apiKey), forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if server == .openRouter {
            for (k, v) in Self.attribution { req.setValue(v, forHTTPHeaderField: k) }
        }

        let (data, resp) = try await session.data(for: req, delegate: RejectModelRedirects())
        try Task.checkCancellation()
        guard let http = resp as? HTTPURLResponse else { throw LLMError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else {
            // Do not propagate an error payload: upstream may echo request bytes.
            throw LLMError.http(status: http.statusCode, body: "")
        }
        return try Self.parseContent(data)
    }

    /// Достаёт choices[0].message.content из ответа.
    static nonisolated func parseContent(_ data: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { throw LLMError.decode }
        guard !content.isEmpty else { throw LLMError.emptyResponse }
        return content
    }
}

extension OpenRouterClient: ChatCompleter {}
