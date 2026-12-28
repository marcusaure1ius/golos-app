import Testing
import Foundation
import DictationKit
@testable import golos_meet

/// Интеграционный тест: реальный прогон полного пайплайна
/// ProcessingPipeline → LocalASR → sidecar golos-asr → GigaAM → TranscriptMerger → артефакты.
///
/// Без явно выбранного аудио Swift Testing помечает проверку как пропущенную.
/// После выбора аудио все входные файлы должны быть доступны.
///   GOLOS_MEET_ASR_BIN   — путь к release-бинарю sidecar (asr/target/release/golos-asr)
///   GOLOS_MEET_GIGAAM_DIR — путь к каталогу модели GigaAM CTC (model.onnx + vocab.txt)
///   GOLOS_MEET_E2E_SRC — явно выбранный каталог записи-источника (mic.wav + system.wav).

@MainActor
@Suite struct PipelineE2ETests {

    /// Synthetic fixtures only. Presence of a model on a developer's Mac never
    /// opts in to reading recordings, launching Whisper or accepting empty output.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_MEET_WHISPER_E2E_BIN"] != nil))
    func whisperRecognisesBothSyntheticTracksLocally() async throws {
        let env = ProcessInfo.processInfo.environment
        let model = URL(fileURLWithPath: try #require(env["GOLOS_MEET_WHISPER_E2E_BIN"]))
        let binary = URL(fileURLWithPath: try #require(env["GOLOS_MEET_ASR_BIN"]))
        let directory = URL(fileURLWithPath: try #require(env["GOLOS_MEET_E2E_SYNTHETIC"]))
        try #require(SpeechModels.matchesWhisper(model))
        let engine = LocalASR(sidecarURL: binary, engine: .whisper, modelPath: model)
        do {
            for (name, words) in [("mic.wav", ["мария", "пятниц", "четверг"]),
                                 ("system.wav", ["команд", "документ"])] {
                let audio = directory.appendingPathComponent(name)
                let segments = try await engine.transcribe(fileURL: audio)
                let text = segments.map(\.text).joined(separator: " ").lowercased()
                #expect(words.allSatisfy { text.contains($0) })
                #expect(!segments.isEmpty && segments.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
            }
        } catch {
            await engine.shutdown()
            throw error
        }
        await engine.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_MEET_E2E_SRC"] != nil))
    func realGigaAMPipelineProducesTranscript() async throws {
        let env = ProcessInfo.processInfo.environment
        let srcDir = URL(fileURLWithPath: try #require(env["GOLOS_MEET_E2E_SRC"]))
        let asrBin = try #require(env["GOLOS_MEET_ASR_BIN"])
        let gigaamDir = try #require(env["GOLOS_MEET_GIGAAM_DIR"])
        try #require(env["GOLOS_MEET_E2E_SRC"]?.hasPrefix("/") == true)
        try #require(asrBin.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: asrBin))
        try #require(gigaamDir.hasPrefix("/"))
        let install = GigaAMInstallation(primary: URL(fileURLWithPath: gigaamDir))
        let gigaamURL = try #require(await install.verifiedDirectory())

        // Временная папка встречи
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gm-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Копируем аудио-дорожки
        try FileManager.default.copyItem(
            at: srcDir.appendingPathComponent("mic.wav"),
            to: tempDir.appendingPathComponent("mic.wav"))
        try FileManager.default.copyItem(
            at: srcDir.appendingPathComponent("system.wav"),
            to: tempDir.appendingPathComponent("system.wav"))

        // meta.json: длительность 600 с, чтобы пройти порог >300
        let now = Date()
        let meetingId = tempDir.lastPathComponent
        let meta = MeetingMeta(
            id: meetingId,
            source: "kontur.talk",
            startedAt: now.addingTimeInterval(-600),
            endedAt: now,
            durationSeconds: 600,
            status: .recording,
            asrModel: nil,
            title: "Встреча 09:44",
            schemaVersion: currentMetaSchemaVersion)
        try meta.write(to: tempDir.appendingPathComponent("meta.json"))

        // Прогон пайплайна с реальным LocalASR + реальным sidecar
        let executable = URL(fileURLWithPath: asrBin)
        let pipeline = ProcessingPipeline(asrFactory: {
            LocalASR(sidecarURL: executable, engine: .gigaam, modelPath: gigaamURL)
        })
        let issue = await pipeline.process(folder: tempDir)
        try #require(issue == nil)

        // ── Assertions ──────────────────────────────────────────────────────────

        // 1. transcript.json существует и декодируется в Transcript с ≥1 сегментом
        let transcriptURL = tempDir.appendingPathComponent("transcript.json")
        #expect(FileManager.default.fileExists(atPath: transcriptURL.path),
                "transcript.json должен существовать после успешного прогона пайплайна")

        let transcriptData = try Data(contentsOf: transcriptURL)
        let dec = JSONDecoder()
        let transcript = try dec.decode(Transcript.self, from: transcriptData)
        #expect(transcript.segments.count >= 1,
                "транскрипт должен содержать хотя бы 1 сегмент; получено: \(transcript.segments.count)")

        // 2. transcript.md существует и не пустой
        let mdURL = tempDir.appendingPathComponent("transcript.md")
        #expect(FileManager.default.fileExists(atPath: mdURL.path),
                "transcript.md должен существовать")
        let mdContent = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(!mdContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "transcript.md не должен быть пустым")

        // 3. meta.json обновлён: status == .ready, asrModel == "gigaam-v3"
        let metaURL = tempDir.appendingPathComponent("meta.json")
        let reloaded = try MeetingMeta.decoded(Data(contentsOf: metaURL))
        #expect(reloaded.status == .ready,
                "статус встречи должен быть .ready; получено: \(String(describing: reloaded.status))")
        #expect(reloaded.asrModel == "gigaam-v3",
                "asrModel должен быть 'gigaam-v3'; получено: \(reloaded.asrModel ?? "nil")")
        #expect(reloaded.title == "Встреча 09:44",
                "title должен сохраняться через пайплайн; получено: \(reloaded.title ?? "nil")")
        #expect(reloaded.schemaVersion == currentMetaSchemaVersion,
                "schemaVersion должен сохраняться; получено: \(String(describing: reloaded.schemaVersion))")

        // 4. Хотя бы один сегмент содержит непустой текст
        let nonEmpty = transcript.segments.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasSpeech = !nonEmpty.isEmpty
        #expect(hasSpeech)
        if let generated = env["GOLOS_MEET_E2E_SYNTHETIC"] {
            // A single healthy channel used to mask a missing or swapped second
            // track. Milena says different words in the two fixture recordings.
            try #require(URL(fileURLWithPath: generated).standardizedFileURL == srcDir.standardizedFileURL)
            let microphone = nonEmpty.filter { $0.speaker == .me }.map(\.text).joined(separator: " ").lowercased()
            let others = nonEmpty.filter { $0.speaker == .participants }.map(\.text).joined(separator: " ").lowercased()
            #expect(["мария", "четверг", "пятниц"].allSatisfy(microphone.contains))
            #expect(["команд", "документ"].allSatisfy(others.contains))
            #expect(!microphone.contains("документ") && !others.contains("мария"))
            #expect(nonEmpty.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
            #expect(zip(nonEmpty, nonEmpty.dropFirst()).allSatisfy { $0.start <= $1.start })
            #expect(mdContent.lowercased().contains("мария") && mdContent.lowercased().contains("документ"))
        }

        // No transcript text in logs, even when the developer opts in to personal audio.
        print("[PipelineE2ETests] Всего сегментов: \(transcript.segments.count)")
    }
}
