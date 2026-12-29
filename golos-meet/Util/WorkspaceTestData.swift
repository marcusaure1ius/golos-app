#if DEBUG
import Foundation

/// The two launches exercise existing data and an incoming transcript separately.
/// No access to production storage, credentials, microphone or model downloads.
@MainActor enum WorkspaceTestData {
    static func prepare(projects: ProjectLibrary, documents: DocumentLibrary) async throws {
        guard UnifiedRuntime.smoke, AppRuntime.isTestHost,
              case .testing = AppRuntime.requireProfile(), AppPaths.appSupport == AppRuntime.testStorage,
              let seed = (AppRuntime.acceptance == nil ? ProcessInfo.processInfo.environment["GOLOS_MEET_UI_E2E_SEED"] : "workspace-agent"),
              ["workspace", "workspace-ready", "workspace-long", "workspace-agent"].contains(seed) else { return }
        let store = projects.store
        let snapshot = try await store.snapshot()
        if seed == "workspace-ready" {
            guard let owner = snapshot.projects.first(where: { $0.name == "Атлас" }) else { throw CocoaError(.fileNoSuchFile) }
            try await recording(store: store, id: "review-late", project: owner.id,
                                title: "Проверка поставки", point: "Передать образец на склад",
                                text: "Решили отправить образец в среду.", offset: 3600)
            return
        }
        guard snapshot.projects.isEmpty else { return }
        let atlas = try await store.createProject(name: "Атлас")
        let bay = try await store.createProject(name: "Берег")
        if seed == "workspace-agent" {
            try await store.setCloudPolicy(.askEveryTime, for: atlas.id)
            let calls: [(String, String, String, [ActionPoint])] = [
                ("Старт", "Юля проверит данные.", "Мария обновит баннер.", [
                    .init(id: UUID(), text: "Проверить данные", owner: "Юля"),
                    .init(id: UUID(), text: "Обновить баннер", owner: "Мария")
                ]),
                ("Дизайн", "Алексей подготовит макет к пятнице.", "Возможно, Лиза отправит смету?", [
                    .init(id: UUID(), text: "Подготовить макет", owner: "Алексей")
                ]),
                ("Релиз", "Задачу обновить баннер отменили.", "Юля согласует релиз.", [
                    .init(id: UUID(), text: "Согласовать релиз", owner: "Юля")
                ])
            ]
            for (index, call) in calls.enumerated() {
                try await recording(store: store, id: "agent-flow-\(index)", project: atlas.id, title: call.0,
                                    text: call.1 + " " + call.2, offset: Double(86_400 * (index + 1)), segments: [
                                        .init(start: 31, end: 36, speaker: .participants, text: call.1),
                                        .init(start: 85, end: 89, speaker: .participants, text: call.2)
                                    ], actions: call.3)
            }
        }
        if seed == "workspace-long" {
            // Beyond both the recent list and the first screen of a transcript.
            let key = "Кварцевый зонд хранится в отсеке номер 7319."
            let rows = (0..<1536).map { i -> TranscriptSegment in
                let start = Double(i * 6)
                let line = i == 1299 ? key : "Отметили положение датчика на этапе \(i + 1)."
                return .init(start: start, end: start + 4, speaker: .participants, text: line)
            }
            try await recording(store: store, id: "review-long", project: atlas.id,
                                title: "Большая проверка", point: "Сверить журнал", text: "Проверили оборудование.",
                                offset: -100_000, segments: rows)
            for i in 1...12 {
                try await recording(store: store, id: "review-short-\(i)", project: atlas.id,
                                    title: "Короткая проверка \(i)", point: "Уточнить итоги", text: "Перерыв.",
                                    offset: Double(-2_000 * i))
            }
        }
        try await recording(store: store, id: "review-atlas", project: atlas.id,
                            title: "Итоги пилота", point: "Назначить приёмку образцов",
                            text: "Решили проверить фиолетовый образец на участке семь.", offset: -900)
        try await recording(store: store, id: "review-bay", project: bay.id,
                            title: "Итоги пилота", point: "Проверить причал",
                            text: "Решили перенести разгрузку на западный причал.", offset: -300)
        let file = AppRuntime.testStorage.appendingPathComponent("Условия.txt")
        try "Партия Сапфир стоит 3600 рублей. Проверка на складе.".write(to: file, atomically: true, encoding: .utf8)
        let first = try await documents.importer.importFile(id: UUID(), url: file, projectIDs: [atlas.id]) { _ in }
        try "Партия Сапфир стоит 4700 рублей. Проверка на производстве.".write(to: file, atomically: true, encoding: .utf8)
        _ = try await documents.importer.importFile(id: UUID(), url: file, projectIDs: [atlas.id],
                                                     targetID: first.documentID) { _ in }
    }

    private static func recording(store: ProjectStore, id: String, project: UUID, title: String,
                                  point: String? = nil, text: String, offset: TimeInterval,
                                  segments: [TranscriptSegment]? = nil, actions: [ActionPoint]? = nil) async throws {
        let dir = AppPaths.meetingDir(id)
        let manager = FileManager.default
        let start = Date(timeIntervalSince1970: 1_782_900_000 + offset)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        // Silence exercises the real player, timing, labels and seeking with
        // no microphone access. The other project intentionally lacks audio.
        if id == "review-atlas" {
            for track in ["mic.wav", "system.wav"] {
                let wav = try WavWriter(url: dir.appendingPathComponent(track))
                await wav.append(Data(count: 140 * 16_000 * 2))
                try await wav.finalize()
            }
        }
        let duration = Int(segments?.last?.end ?? 140)
        let meta = MeetingMeta(id: id, source: "test", startedAt: start,
                               endedAt: start.addingTimeInterval(Double(duration)), durationSeconds: duration,
                               status: .ready, asrModel: nil, title: title, schemaVersion: 1)
        try MeetingMeta.encoded(meta).write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        let transcript = Transcript(meetingId: id, asrModel: "test", segments: segments ?? [
            .init(start: 8, end: 15, speaker: .participants, text: "Обсудили варианты поставки."),
            .init(start: 68, end: 78, speaker: .me, text: text),
            .init(start: 104, end: 110, speaker: .participants, text: "Мария подготовит документы к пятнице.")
        ])
        try JSONEncoder().encode(transcript).write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
        try MeetingInsights(meetingId: id, llmModel: "test", generatedAt: start, title: title,
                            summary: text, actionPoints: actions ?? point.map { [ActionPoint(id: UUID(), text: $0, owner: "Мария")] } ?? [],
                            schemaVersion: 1).write(to: dir.appendingPathComponent("insights.json"))
        try await store.assignMeeting(id, to: [project])
    }
}
#endif
