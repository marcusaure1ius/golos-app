import Foundation

nonisolated enum MeetingSummaryIssue: Error, Equatable, LocalizedError {
    case blocked, unassigned, missing, stale, invalidApproval, busy, key, provider, storage

    var errorDescription: String? {
        switch self {
        case .unassigned: "Сначала добавь встречу в проект. Его настройки определяют, можно ли использовать OpenRouter."
        case .blocked: "Один из проектов разрешает только локальную обработку."
        case .missing: "Не удалось прочитать расшифровку. Обнови список встреч."
        case .stale: "Встреча, модель или разрешения изменились. Проверь данные заново."
        case .invalidApproval: "Нужно разовое подтверждение для каждого проекта."
        case .busy: "Встреча уже обрабатывается. Дождись завершения."
        case .key: "Проверь ключ OpenRouter в настройках подключений."
        case .provider: "Не удалось получить конспект. Проверь доступ к модели и повтори попытку."
        case .storage: "Не удалось сохранить конспект. Проверь свободное место на Mac."
        }
    }
}

nonisolated struct MeetingSummaryCheckpoint: Equatable, Sendable {
    let epoch: String
    let projects: [KnowledgeProject]
    let assignedManually: Bool
}

/// A one-use authorization covers one exact transcript, its owners, and a model.
/// The gate runs before each HTTP attempt and before saving the response.
@MainActor final class MeetingSummaryConsent: Identifiable {
    let id = UUID()
    let meetingID: String
    let folder: URL
    let model: String
    let transcript: Transcript
    let checkpoint: MeetingSummaryCheckpoint
    let store: ProjectStore
    private let configured: @MainActor () -> String
    private var used = false

    private init(folder: URL, model: String, transcript: Transcript, checkpoint: MeetingSummaryCheckpoint,
                 store: ProjectStore, configured: @escaping @MainActor () -> String) {
        meetingID = transcript.meetingId
        self.folder = folder
        self.model = model
        self.transcript = transcript
        self.checkpoint = checkpoint
        self.store = store
        self.configured = configured
    }

    var owners: [KnowledgeProject] { checkpoint.projects }
    var required: Set<UUID> {
        // The active automatic assignment may describe an older transcript.
        // Only a person can authorize sharing until the project is confirmed.
        Set(owners.filter { !checkpoint.assignedManually || $0.cloudPolicy == .askEveryTime }.map(\.id))
    }
    var blocked: Bool { owners.isEmpty || owners.contains { $0.cloudPolicy == .localOnly } }

    static func prepare(id: String, folder: URL, store: ProjectStore,
                        configured: @escaping @MainActor () -> String) async throws -> MeetingSummaryConsent {
        let model = configured()
        guard folder.lastPathComponent == id, !model.isEmpty else { throw MeetingSummaryIssue.stale }
        let before = try await store.summaryCheckpoint(meetingID: id)
        let value = try read(id: id, folder: folder)
        let after = try await store.summaryCheckpoint(meetingID: id)
        guard after == before, configured() == model else { throw MeetingSummaryIssue.stale }
        return .init(folder: folder, model: model, transcript: value, checkpoint: before, store: store, configured: configured)
    }

    private static func read(id: String, folder: URL) throws -> Transcript {
        let file = folder.appendingPathComponent("transcript.json")
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              size.isRegularFile == true, size.isSymbolicLink != true, (size.fileSize ?? .max) <= 50_000_000,
              let data = try? Data(contentsOf: file), data.count <= 50_000_000,
              let value = try? JSONDecoder().decode(Transcript.self, from: data), value.meetingId == id,
              !value.segments.isEmpty else { throw MeetingSummaryIssue.missing }
        return value
    }

    func issue(approvals: Set<UUID>, client: ChatCompleter) throws -> InsightsGenerator {
        guard !used else { throw MeetingSummaryIssue.invalidApproval }
        guard !owners.isEmpty else { throw MeetingSummaryIssue.unassigned }
        guard !blocked else { throw MeetingSummaryIssue.blocked }
        guard approvals == required else { throw MeetingSummaryIssue.invalidApproval }
        used = true
        var consumed = false
        return InsightsGenerator(client: client, model: model, authorize: { [self] input, id, choice in
            guard !consumed else { throw MeetingSummaryIssue.invalidApproval }
            consumed = true
            return try await gate(input: input, id: id, choice: choice)
        })
    }

    static func automatic(folder: URL, store: ProjectStore, client: ChatCompleter,
                          enabled: @escaping @MainActor () -> Bool, configured: @escaping @MainActor () -> String) -> InsightsGenerator? {
        guard enabled() else { return nil }
        return InsightsGenerator(client: client, model: configured(), authorize: { input, id, choice in
            let context = try await prepare(id: id, folder: folder, store: store, configured: configured)
            guard context.checkpoint.assignedManually, !context.blocked, context.required.isEmpty else { throw MeetingSummaryIssue.blocked }
            let check = try await context.gate(input: input, id: id, choice: choice)
            return {
                try await check()
                guard await enabled() else { throw MeetingSummaryIssue.stale }
            }
        })
    }

    private func gate(input: Transcript, id: String, choice: String) async throws -> InsightsGenerator.Gate {
        guard input == transcript, id == meetingID, choice == model else { throw MeetingSummaryIssue.stale }
        return { [self] in try await validate() }
    }

    private func validate() async throws {
        try Task.checkCancellation()
        let live = try await store.summaryCheckpoint(meetingID: meetingID)
        try Task.checkCancellation()
        guard live == checkpoint, model == configured(), try Self.read(id: meetingID, folder: folder) == transcript else {
            throw MeetingSummaryIssue.stale
        }
    }
}
