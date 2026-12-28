import CryptoKit
import Foundation
import WorkspaceKit

/// Only server addresses and the explicitly selected model IDs are persisted.
/// A key belongs to one immutable API root. Even two paths on a host are distinct.
struct ChatConnections: Codable, Equatable {
    private(set) var servers: [ModelEndpoint] = [.openRouter]
    private(set) var selected = ModelEndpoint.openRouter
    private(set) var models: [String: String] = [:]
    private(set) var revision = UUID()

    init() {}

    func route(fallback: String) -> ModelRoute {
        ModelRoute(endpoint: selected, model: models[selected.id] ?? fallback, revision: revision)
    }

    static func load(_ data: Data?) -> Self {
        guard let data, let value = try? JSONDecoder().decode(Self.self, from: data),
              value.servers.first == .openRouter, value.servers.contains(value.selected),
              Set(value.servers).count == value.servers.count,
              value.selected == .openRouter || value.models[value.selected.id] != nil,
              value.models.allSatisfy({ id, name in
                  value.servers.contains { $0.id == id } && ModelEndpoint.validModel(name)
              }) else { return Self() }
        return value
    }

    mutating func register(_ endpoint: ModelEndpoint) {
        if !servers.contains(endpoint) { servers.append(endpoint) }
        revision = UUID()
    }

    mutating func keepLegacyChatModel(_ name: String) {
        if models[ModelEndpoint.openRouter.id] == nil, ModelEndpoint.validModel(name) {
            models[ModelEndpoint.openRouter.id] = name
        }
    }

    mutating func select(_ endpoint: ModelEndpoint, model: String, excluding key: String = "") throws {
        guard servers.contains(endpoint), ModelEndpoint.validModel(model),
              key.isEmpty || !model.contains(key) else { throw ModelConnectionError.invalid }
        models[endpoint.id] = model
        selected = endpoint
        revision = UUID()
    }

    mutating func forget(_ endpoint: ModelEndpoint) {
        if endpoint != .openRouter {
            servers.removeAll { $0 == endpoint }
            models[endpoint.id] = nil
            if selected == endpoint { selected = .openRouter }
        }
        revision = UUID()
    }
}

extension ModelEndpoint {
    var keyAccount: String {
        if self == .openRouter { return Keychain.openRouterAccount }
        let signature = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return "chat-api-" + signature
    }

    func storedKey() throws -> String {
        guard !AppRuntime.isTestHost, !AppRuntime.uiTestShell else {
            if loopback && AppRuntime.uiTestShell { return "" }
            throw LLMError.noAPIKey
        }
        guard let data = try Keychain.readChecked(account: keyAccount) else { return "" }
        guard let key = String(data: data, encoding: .utf8), !key.isEmpty else { throw LLMError.noAPIKey }
        return key
    }
}
