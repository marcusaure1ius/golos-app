import Foundation
import Testing
import WorkspaceKit
@testable import golos_meet

@MainActor @Suite struct ChatConnectionsTests {
    @Test func backgroundPreferenceDoesNotChangeTheChatModelOrTriggerANewProvider() throws {
        let domain = "ChatConnectionsTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(UISettings.GenerationModel.qwen.rawValue, forKey: "llm.generationModel")
        let settings = UISettings(defaults: defaults)
        let previous = settings.chatRoute
        #expect(previous.model == UISettings.GenerationModel.qwen.rawValue)
        settings.generationModel = .deepSeek
        #expect(settings.chatRoute == previous)
        let restored = UISettings(defaults: defaults)
        #expect(restored.generationModel == .deepSeek)
        #expect(restored.chatRoute == previous)
        try restored.connections.select(.openRouter, model: "custom-v2")
        restored.generationModel = .qwen
        #expect(UISettings(defaults: defaults).chatRoute.model == "custom-v2")
    }

    @Test func profilesKeepTheOldAccountSeparateAndInvalidatePreviousConsent() throws {
        let first = try ModelEndpoint("https://example.test/v1")
        let second = try ModelEndpoint("https://example.test/other/v1")
        let local = try ModelEndpoint("http://localhost:8080")
        #expect(first.keyAccount != second.keyAccount)
        #expect(first.keyAccount != Keychain.openRouterAccount)
        #expect(ModelEndpoint.openRouter.keyAccount == Keychain.openRouterAccount)
        var directory = ChatConnections()
        let fallback = UISettings.GenerationModel.qwen.rawValue
        let old = directory.route(fallback: fallback)
        #expect(old.endpoint == .openRouter)
        #expect(old.model == fallback)
        #expect(throws: ModelConnectionError.invalid) { try directory.select(first, model: "abc") }
        directory.register(first)
        directory.register(local)
        #expect(directory.selected == .openRouter)
        try directory.select(first, model: "custom-v2")
        let approved = directory.route(fallback: fallback)
        directory.register(first)
        #expect(directory.route(fallback: fallback) != approved)
        #expect(directory.servers == [.openRouter, first, local])
        try directory.select(local, model: "local")
        let bytes = try JSONEncoder().encode(directory)
        #expect(ChatConnections.load(bytes) == directory)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(first.keyAccount))
        directory.forget(first)
        #expect(directory.models[first.id] == nil)
        #expect(directory.selected == local)
        directory.forget(local)
        #expect(directory.selected == .openRouter)
        #expect(directory.route(fallback: fallback) != old)
    }

    @Test func invalidPreferencesCannotRouteRequestsToPlainHTTP() throws {
        let valid = try ModelEndpoint("https://example.test/v1")
        var directory = ChatConnections()
        directory.register(valid)
        try directory.select(valid, model: "test")
        let text = String(decoding: try JSONEncoder().encode(directory), as: UTF8.self)
        let invalid = Data(text.replacingOccurrences(of: "https:", with: "http:").utf8)
        #expect(ChatConnections.load(invalid).servers == [.openRouter])
    }

    @Test func pastedCredentialCannotBecomePublicMetadata() throws {
        let secret = "test-api-secret-123"
        let address = try ModelEndpoint("https://example.test/\(secret)/v1")
        #expect(throws: ModelConnectionError.address) { _ = try address.bearer(secret) }
        #expect(throws: ModelConnectionError.address) { _ = try ModelEndpoint("https://unit.test/sk-not-a-real-long-key/v1") }
        var directory = ChatConnections()
        for name in [secret, "prefix-\(secret)", "sk-not-a-real-long-key"] {
            #expect(throws: ModelConnectionError.invalid) { try directory.select(.openRouter, model: name, excluding: secret) }
        }
        #expect(directory.models.isEmpty)
    }
}
