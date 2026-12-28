// golos-meetTests/OpenRouterClientTests.swift
import Testing
import Foundation
import WorkspaceKit
@testable import golos_meet

/// Мок-перехватчик: очередь ответов (status, body) + захват последнего запроса.
final class MockURLProtocol: URLProtocol {
    struct Stub {
        let status: Int
        let body: Data
        var redirect: URL? = nil
    }
    nonisolated(unsafe) static var stubs: [Stub] = []
    nonisolated(unsafe) static var lastRequestBody: Data?
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        MockURLProtocol.lastRequest = request
        MockURLProtocol.lastRequestBody = request.httpBody
            ?? request.httpBodyStream.map { stream in
                stream.open(); defer { stream.close() }
                var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }
                    data.append(buf, count: n)
                }
                return data
            }
        let stub = MockURLProtocol.stubs.isEmpty
            ? Stub(status: 200, body: Data())
            : MockURLProtocol.stubs.removeFirst()
        let resp = HTTPURLResponse(url: request.url!, statusCode: stub.status,
                                   httpVersion: nil, headerFields: stub.redirect.map { ["Location": $0.absoluteString] })!
        if let target = stub.redirect {
            var forwarded = request
            forwarded.url = target
            client?.urlProtocol(self, wasRedirectedTo: forwarded, redirectResponse: resp)
            // When the task delegate declines, the URL loading system expects
            // the original response to complete, not a permanently open task.
        }
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// .serialized: тесты делят MockURLProtocol.stubs (nonisolated(unsafe) static) — параллельный прогон гонит состояние.
@Suite(.serialized) struct OpenRouterClientTests {
    private func makeClient() -> OpenRouterClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        cfg.timeoutIntervalForResource = 5
        return OpenRouterClient(apiKey: "sk-or-test", session: URLSession(configuration: cfg))
    }
    private func chatBody(_ content: String) -> Data {
        Data("""
        {"choices":[{"message":{"role":"assistant","content":\(jsonString(content))}}]}
        """.utf8)
    }
    private func jsonString(_ s: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: [s]), as: UTF8.self)
            .dropFirst().dropLast().description // "[\"...\"]" → "\"...\""
    }

    @Test func customEndpointDiscoveryAndChatUseTheirOwnCredentialsAndURLs() async throws {
        let session = makeClient().session
        let server = try ModelEndpoint("https://example.test/ai/v1/")
        MockURLProtocol.stubs = [
            .init(status: 200, body: Data(#"{"data":[{"id":"qwen"},{"id":"llama"},{"id":"qwen"}]}"#.utf8)),
            .init(status: 200, body: chatBody("локальная проверка"))
        ]
        let names = try await server.discover(key: "unit-test-key", session: session)
        #expect(names == ["llama","qwen"])
        let listing = try #require(MockURLProtocol.lastRequest)
        #expect(listing.url?.absoluteString == "https://example.test/ai/v1/models")
        #expect(listing.httpMethod == "GET")
        #expect(listing.value(forHTTPHeaderField: "Authorization") == "Bearer unit-test-key")
        #expect(MockURLProtocol.lastRequestBody == nil)
        let client = OpenRouterClient(session: session, server: server, readKey: { "unit-test-key" })
        let answer = try await client.complete(model: names[0], messages: [.init(role: "user", content: "ping")], responseFormat: nil)
        #expect(answer == "локальная проверка")
        let chat = try #require(MockURLProtocol.lastRequest)
        #expect(chat.url?.absoluteString == "https://example.test/ai/v1/chat/completions")
        #expect(chat.value(forHTTPHeaderField: "Authorization") == "Bearer unit-test-key")
        #expect(chat.value(forHTTPHeaderField: "HTTP-Referer") == nil)
        #expect(chat.value(forHTTPHeaderField: "X-Title") == nil)
    }

    @Test func localServerUsesNoAuthorizationAndModelDiscoveryRefusesRedirects() async throws {
        let session = makeClient().session
        let endpoint = try ModelEndpoint("http://127.0.0.1:8184")
        MockURLProtocol.stubs = [
            .init(status: 307, body: Data(), redirect: URL(string: "https://example.test/list")),
            .init(status: 200, body: chatBody("готово"))
        ]
        await #expect(throws: ModelConnectionError.http(307)) {
            try await endpoint.discover(key: "unit-test-key", session: session)
        }
        #expect(MockURLProtocol.stubs.count == 1)
        let local = OpenRouterClient(session: session, server: endpoint, readKey: { "" })
        _ = try await local.complete(model: "example", messages: [.init(role: "user", content: "ping")], responseFormat: nil)
        #expect(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func sendsAuthHeadersAndOpenAIBody() async throws {
        MockURLProtocol.stubs = [.init(status: 200, body: chatBody("привет"))]
        let out = try await makeClient().complete(
            model: "qwen/qwen3.6-flash",
            messages: [ChatMessage(role: "user", content: "ping")],
            responseFormat: nil)
        #expect(out == "привет")
        let req = MockURLProtocol.lastRequest!
        #expect(req.url?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or-test")
        #expect(req.value(forHTTPHeaderField: "X-Title") == "golos-meet")
        let body = try JSONSerialization.jsonObject(with: MockURLProtocol.lastRequestBody!) as! [String: Any]
        #expect(body["model"] as? String == "qwen/qwen3.6-flash")
        #expect(body["stream"] == nil)                 // не-стриминг
        #expect(body["response_format"] == nil)        // не слать nil
        let msgs = body["messages"] as! [[String: Any]]
        #expect(msgs.first?["content"] as? String == "ping")
    }

    @Test func retriesOn5xxThenSucceeds() async throws {
        MockURLProtocol.stubs = [
            .init(status: 503, body: Data("upstream".utf8)),
            .init(status: 200, body: chatBody("ок")),
        ]
        let out = try await makeClient().complete(
            model: "m", messages: [ChatMessage(role: "user", content: "x")], responseFormat: nil)
        #expect(out == "ок")
        #expect(MockURLProtocol.stubs.isEmpty)         // обе попытки израсходованы
    }

    @Test func redirectFixtureActuallyForwardsAnUnguardedRequest() async throws {
        // Control for the refusal test: a mock that simply reported 307
        // would also pass if the delegate were accidentally removed.
        let from = try #require(URL(string: "https://synthetic.invalid/start"))
        let to = try #require(URL(string: "https://synthetic.invalid/replayed"))
        MockURLProtocol.stubs = [
            .init(status: 307, body: Data(), redirect: to),
            .init(status: 200, body: Data("fixture".utf8))
        ]
        var request = URLRequest(url: from)
        request.httpMethod = "POST"
        request.httpBody = Data("local-fixture".utf8)
        _ = try await makeClient().session.data(for: request)
        #expect(MockURLProtocol.lastRequest?.url == to)
        #expect(MockURLProtocol.stubs.isEmpty)
    }

    @Test func redirectCannotReplayAnApprovedMessageOrItsAuthorization() async throws {
        // The URL protocol intercepts ALL requests, including the fictional destination.
        let target = try #require(URL(string: "https://not-approved.invalid/inbox"))
        MockURLProtocol.stubs = [
            .init(status: 307, body: Data(), redirect: target),
            .init(status: 200, body: chatBody("must not run"))
        ]
        let gate = RetryEgressGate()
        do {
            _ = try await makeClient().complete(model: "m", messages: [.init(role: "user", content: "synthetic-fragment")],
                responseFormat: nil, beforeSending: { try await gate.check() })
            Issue.record("A redirected request was accepted")
        } catch {
            #expect(!String(describing: error).contains("synthetic-fragment"))
        }
        #expect(await gate.calls == 1)
        #expect(MockURLProtocol.stubs.count == 1)
        #expect(MockURLProtocol.lastRequest?.url == OpenRouterClient.endpoint)
    }

    @Test func errorPayloadAndCookiesAreNeverRetainedInProductionOrReturnedToTheCaller() async throws {
        let configuration = OpenRouterClient(apiKey: "synthetic").session.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        MockURLProtocol.stubs = [.init(status: 403, body: Data("synthetic-sensitive-payload".utf8))]
        do {
            _ = try await makeClient().complete(model: "m", messages: [], responseFormat: nil)
            Issue.record("Forbidden request unexpectedly succeeded")
        } catch {
            #expect(!String(describing: error).contains("synthetic-sensitive-payload"))
            guard case LLMError.http(403, _) = error else { Issue.record("Wrong failure type"); return }
        }
        let request = try #require(MockURLProtocol.lastRequest)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(!request.httpShouldHandleCookies)
    }

    @Test func redirectStatusWithoutLocationIsNotRetried() async throws {
        MockURLProtocol.stubs = [
            .init(status: 308, body: Data("synthetic".utf8)),
            .init(status: 200, body: chatBody("do not resend"))
        ]
        await #expect(throws: LLMError.http(status: 308, body: "")) {
            _ = try await makeClient().complete(model: "m", messages: [], responseFormat: nil)
        }
        #expect(MockURLProtocol.stubs.count == 1)
    }

    @Test func malformedSuccessfulReplyDoesNotSendTheQuestionAgain() async throws {
        MockURLProtocol.stubs = [
            .init(status: 200, body: Data("not a response".utf8)),
            .init(status: 200, body: chatBody("do not ask twice"))
        ]
        await #expect(throws: LLMError.decode) {
            _ = try await makeClient().complete(model: "m", messages: [], responseFormat: nil)
        }
        #expect(MockURLProtocol.stubs.count == 1)
    }

    @Test(arguments: ["", "rotated-local-test-key"])
    func changingCredentialsDuringBackoffRequiresANewRequest(_ next: String) async throws {
        MockURLProtocol.stubs = [
            .init(status: 503, body: Data("synthetic".utf8)),
            .init(status: 200, body: chatBody("do not send"))
        ]
        // A change takes effect only AFTER the first request, independent of
        // how many times the client consults the key store before it sends.
        MockURLProtocol.lastRequest = nil
        let client = OpenRouterClient(session: makeClient().session, readKey: {
            MockURLProtocol.lastRequest == nil ? "initial-local-test-key" : next
        })
        await #expect(throws: LLMError.noAPIKey) {
            _ = try await client.complete(model: "m", messages: [], responseFormat: nil)
        }
        #expect(MockURLProtocol.lastRequest != nil)
        #expect(MockURLProtocol.stubs.count == 1)
    }

    @Test(arguments: ["", "replacement-local-test-key"])
    func keyRemovedOrChangedDuringAccessCheckPreventsTheFirstPOST(_ replacement: String) async throws {
        MockURLProtocol.stubs = [.init(status: 200, body: chatBody("must remain unused"))]
        MockURLProtocol.lastRequest = nil
        let keys = TestCredentialStore()
        let client = OpenRouterClient(session: makeClient().session, readKey: { await keys.current })
        await #expect(throws: LLMError.noAPIKey) {
            _ = try await client.complete(model: "m", messages: [], responseFormat: nil, beforeSending: {
                await keys.replace(with: replacement)
            })
        }
        #expect(MockURLProtocol.lastRequest == nil)
        #expect(MockURLProtocol.stubs.count == 1)
    }

    @Test func failsFastOn4xx() async throws {
        MockURLProtocol.stubs = [.init(status: 401, body: Data("bad key".utf8))]
        await #expect(throws: LLMError.self) {
            _ = try await makeClient().complete(
                model: "m", messages: [ChatMessage(role: "user", content: "x")], responseFormat: nil)
        }
        #expect(MockURLProtocol.stubs.isEmpty)         // ровно одна попытка (без ретрая)
    }
    @Test func guardedTransportDoesNotSendWhenInitialGateRejects() async throws {
        MockURLProtocol.lastRequest = nil
        MockURLProtocol.stubs = [.init(status: 200, body: chatBody("unused"))]
        let client: ChatCompleter = makeClient()
        await #expect(throws: KnowledgeQuestionError.staleContext) {
            _ = try await client.complete(model: "test", messages: [.init(role: "user", content: "synthetic")],
                responseFormat: nil, beforeSending: { throw KnowledgeQuestionError.staleContext })
        }
        #expect(MockURLProtocol.lastRequest == nil && MockURLProtocol.stubs.count == 1)
    }

    @Test func guardedTransportRevalidatesEachRetryAndDoesNotRetryRejectedGate() async throws {
        MockURLProtocol.stubs = [.init(status: 503, body: Data("retry".utf8)), .init(status: 200, body: chatBody("must not send"))]
        let gate = RetryEgressGate()
        let client: ChatCompleter = makeClient() // protocol dispatch must reach the retry-aware override
        await #expect(throws: KnowledgeQuestionError.staleContext) {
            _ = try await client.complete(model: "test", messages: [.init(role: "user", content: "synthetic")],
                responseFormat: nil, beforeSending: { try await gate.check() })
        }
        #expect(await gate.calls == 2 && MockURLProtocol.stubs.count == 1)
    }

}


private actor TestCredentialStore {
    private(set) var current = "initial-local-test-key"
    func replace(with value: String) { current = value }
}

private actor RetryEgressGate {
    var calls = 0
    func check() throws {
        calls += 1
        if calls > 1 { throw KnowledgeQuestionError.staleContext }
    }
}
