import SwiftUI
import Combine

@MainActor enum ProductionMemoryPanel {
    static func makeModel(projectID: UUID? = nil, meetingID: String? = nil) -> ProjectMemoryPanelModel? {
        // Must precede real shared store/settings/queue/Keychain paths.
        guard !AppRuntime.isTestHost, let queue = ProductionMemoryQueue.shared else { return nil }
        let settings = UISettings.shared
        return .init(store:ProjectLibrary.shared.store,worker:queue.worker,meetingsRoot:AppPaths.meetingsRoot,
            documentsRoot:AppPaths.appSupport.appendingPathComponent("knowledge"),projectID:projectID,meetingID:meetingID,
            enabled:settings.llmEnabled,provider:"OpenRouter · " + settings.generationModel.rawValue,center:.default,
            configuration:settings.$llmEnabled.combineLatest(settings.$generationModel.map(\.rawValue))
                .map { ($0.0,"OpenRouter · " + $0.1) }.eraseToAnyPublisher())
    }
}

extension ProjectMemoryEntry {
    @MainActor private static func memoryModel(_ project: UUID?, _ recording: String?) -> ProjectMemoryPanelModel? {
        #if DEBUG
        if UnifiedRuntime.smoke, AppRuntime.isTestHost, case .testing = AppRuntime.requireProfile(),
           AppPaths.appSupport == AppRuntime.testStorage {
            let store = ProjectLibrary.shared.store
            let folders = AppPaths.appSupport.appendingPathComponent("knowledge")
            let worker = ProjectMemoryQueueWorker(store: store, meetingsRoot: AppPaths.meetingsRoot,
                documentsRoot: folders, client: OfflinePreview(), model: "test")
            return .init(store: store, worker: worker, meetingsRoot: AppPaths.meetingsRoot,
                         documentsRoot: folders, projectID: project, meetingID: recording, enabled: false)
        }
        #endif
        return ProductionMemoryPanel.makeModel(projectID: project, meetingID: recording)
    }

    #if DEBUG
    private struct OfflinePreview: ChatCompleter {
        nonisolated func complete(model: String, messages: [ChatMessage], responseFormat: ResponseFormat?) async throws -> String {
            throw LLMError.noAPIKey
        }
    }
    #endif

    /// Normal application entry retains the guarded production factory.
    init(projectID: UUID? = nil, meetingID: String? = nil,
         onBack: (() -> Void)? = nil, onSettings: (() -> Void)? = nil) {
        self.init(projectID: projectID, meetingID: meetingID, onBack: onBack,
                  onSettings: onSettings, makeModel: Self.memoryModel)
    }
}
