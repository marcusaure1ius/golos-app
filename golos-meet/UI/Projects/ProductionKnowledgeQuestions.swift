import Foundation
import SwiftUI
import WorkspaceKit

/// Shared generation client. The single chat uses WorkspaceQuestionAdapter
/// and the same knowledge service and permission checks as the model tests.
@MainActor enum ProductionKnowledgeQuestions {
    static func makeModel(projectID: UUID? = nil) -> KnowledgeQuestionModel? {
        // Must precede shared library/runtime/settings and any Keychain access.
        guard !AppRuntime.isTestHost, let search = ProductionKnowledgeSearch.service else { return nil }
        let store = ProjectLibrary.shared.store
        let meetings = AppPaths.meetingsRoot, documents = AppPaths.appSupport.appendingPathComponent("knowledge")
        let model = UISettings.shared.generationModel.rawValue
        return KnowledgeQuestionModel(projectID: projectID, providerLabel: "OpenRouter · " + model, center: .default) {
            KnowledgeQuestionService(store: store, search: search, meetingsRoot: meetings, documentsRoot: documents,
                                     client: QuestionOpenRouterClient(), model: model)
        }
    }
}

/// Credentials are resolved only when a permitted send starts. Neither a render
/// nor local retrieval reads Keychain. Tests/isolated hosts inject a fake client.
nonisolated struct QuestionOpenRouterClient: ChatCompleter {
    var server: ModelEndpoint = .openRouter
    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
        try await complete(model: model, messages: messages, responseFormat: responseFormat, beforeSending: {})
    }
    nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?,
                              beforeSending: @escaping @Sendable () async throws -> Void) async throws -> String {
        let client = OpenRouterClient(server: server) { @MainActor in
            try server.storedKey()
        }
        try Task.checkCancellation()
        return try await client.complete(model: model, messages: messages,
            responseFormat: responseFormat, beforeSending: beforeSending)
    }
}
