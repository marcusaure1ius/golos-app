import Foundation
import os

struct PipelineConfig {
    var thresholdSeconds: Int = 300
    /// true (авто-режим): короткие удаляем. false (backfill): сохраняем и обрабатываем.
    var deleteShortAudio: Bool = true
}

enum RecordingIssue: LocalizedError, Equatable {
    case archive, conflictingAudio, missingAudio, recogniser, noSpeech, missingSpeaker, unmatchedExport, transcription, storage

    var errorDescription: String? {
        switch self {
        case .archive: "Не удалось распаковать все дорожки. Проверь свободное место и файлы записи."
        case .conflictingAudio: "Архив и рабочая копия звучат по-разному. Обе записи сохранены. Проверь файлы встречи."
        case .unmatchedExport: "Сохранённый текст отличается от расшифровки. Чтобы не потерять правки, Голос оставил оба файла без изменений. Проверь их в папке встречи."
        case .missingSpeaker: "В новой расшифровке пропали реплики одной из сторон. Прежний текст сохранён. Проверь обе дорожки."
        case .missingAudio: "Аудиодорожки этой встречи не найдены."
        case .recogniser: "Проверь модель распознавания в настройках."
        case .noSpeech: "В новой расшифровке нет речи. Прежний текст сохранён."
        case .transcription: "Не удалось распознать речь. Проверь запись и модель распознавания."
        case .storage: "Не удалось сохранить результат. Проверь свободное место и доступ к папке записи."
        }
    }
}

/// Оркестрация пост-записи: порог → ASR обеих дорожек → merge → артефакты → (LLM) → статус.
final class ProcessingPipeline {
    private let asrFactory: () -> ASRClient?
    private let config: PipelineConfig
    /// Идентификатор ASR-модели; пишется в meta.asrModel и шапку транскрипта.
    private let modelId: String
    private let insightsGenerator: InsightsGenerator?
    private let onTranscriptCommitted: @Sendable (String) -> Void

    init(asrFactory: @escaping () -> ASRClient?,
         config: PipelineConfig = .init(),
         modelId: String = "gigaam-v3",
         insightsGenerator: InsightsGenerator? = nil,
         onTranscriptCommitted: @escaping @Sendable (String) -> Void = { KnowledgeIndexEvents.post(.meeting($0)) }) {
        self.asrFactory = asrFactory
        self.config = config
        self.modelId = modelId
        self.insightsGenerator = insightsGenerator
        self.onTranscriptCommitted = onTranscriptCommitted
    }

    @discardableResult
    func process(folder: URL) async -> RecordingIssue? {
        do { try RecordingFolder.validate(at: folder) } catch { return .storage }
        let metaURL = folder.appendingPathComponent("meta.json")
        guard var meta = try? MeetingMeta.decoded(Data(contentsOf: metaURL)) else {
            Log.pipeline.error("meta.json не прочитан: \(folder.lastPathComponent, privacy: .public)")
            return .storage
        }
        let json = folder.appendingPathComponent("transcript.json")
        let markdown = folder.appendingPathComponent("transcript.md")
        let indexed = RecordingFolder.isRegular(json)
        let hasExport = RecordingFolder.isRegular(markdown)
        let retry = indexed || hasExport
        // Retrying a recovered recording can see a transient status left by
        // the interrupted process. A saved transcript must remain available.
        let previousStatus: MeetingStatus? = (meta.status == .processing || meta.status == .recording || meta.status == .summarizing) ? .ready : meta.status
        let failureStatus: MeetingStatus? = retry ? previousStatus : .failed

        // Короткая встреча в авто-режиме — выбросить.
        if !retry && meta.durationSeconds <= config.thresholdSeconds && config.deleteShortAudio && meta.preserveAudio != true {
            meta.status = .discarded
            do { try meta.write(to: metaURL) } catch { return .storage }
            do {
                try RecordingFolder.removeFile(folder.appendingPathComponent("mic.wav"))
                try RecordingFolder.removeFile(folder.appendingPathComponent("system.wav"))
            } catch { return .storage }
            Log.pipeline.info("\(meta.id, privacy: .public): discarded (<= порога, engine=\(self.modelId, privacy: .public))")
            return nil
        }

        Log.pipeline.info("processing \(meta.id, privacy: .public) engine=\(self.modelId, privacy: .public)")

        // Обе дорожки отсутствуют (встреча архивирована, #129, или дорожки потеряны) —
        // ASR выполнять не по чему, а пустой транскрипт нельзя перезаписью «стирать»
        // существующий (ревью #130, P1-1). Статус не меняем: встреча остаётся как была.
        if !FileManager.default.fileExists(atPath: folder.appendingPathComponent("mic.wav").path),
           !FileManager.default.fileExists(atPath: folder.appendingPathComponent("system.wav").path) {
            Log.pipeline.info("\(meta.id, privacy: .public): дорожек нет (архив/потеря) — обработка пропущена, транскрипт сохранён")
            return .missingAudio
        }

        // No installed recogniser is a setup state. Preserve playable audio,
        // previous transcripts and their provenance for a later manual retry.
        guard let asr = asrFactory() else {
            if meta.status == .recording || meta.status == .processing {
                meta.status = FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.json").path)
                    ? .ready : nil
                writePreservingManualTitle(&meta, to: metaURL)
            }
            Log.pipeline.info("No local recogniser available. Recording retained.")
            return .recogniser
        }
        meta.status = .processing
        guard writePreservingManualTitle(&meta, to: metaURL) else { return .storage }

        var failure: RecordingIssue = .transcription
        do {
            let me = try await transcribeIfExists(asr, folder.appendingPathComponent("mic.wav"))
            let participants = try await transcribeIfExists(asr, folder.appendingPathComponent("system.wav"))
            Log.pipeline.info("\(meta.id, privacy: .public): mic=\(me.count) сегм., system=\(participants.count) сегм.")
            let transcript = TranscriptMerger.merge(
                meetingId: meta.id, asrModel: modelId,
                me: me, participants: participants)
            let title = "Встреча \(meta.id)"
            let export = Data(TranscriptMerger.renderMarkdown(transcript, title: title).utf8)
            failure = .storage
            let previousExport = hasExport ? try RecordingFolder.read(markdown) : nil
            if retry {
                let heard = Self.speakers(in: transcript)
                guard !heard.isEmpty else { throw RecordingIssue.noSpeech }
                // A partial ASR result is not a replacement for a complete
                // conversation. A genuine one-channel session is still valid.
                let priorData = indexed ? try RecordingFolder.read(json) : nil
                let prior = priorData.flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
                if let prior, !Self.speakers(in: prior).isSubset(of: heard) { throw RecordingIssue.missingSpeaker }
                // The Markdown can be the last readable copy after a crash
                // or contain manual edits. Without a verified baseline only
                // an exact reconstruction may repair the missing JSON.
                if let previousExport, !previousExport.isEmpty, previousExport != export {
                    guard let prior,
                          Data(TranscriptMerger.renderMarkdown(prior, title: title).utf8) == previousExport
                    else { throw RecordingIssue.unmatchedExport }
                }
            }
            try Task.checkCancellation()
            let data = try TranscriptMerger.renderJSON(transcript)
            // The JSON is the source of truth for search and citations. If the
            // export fails, don't publish half a new version to the library.
            try export.write(to: markdown, options: .atomic)
            do {
                try data.write(to: json, options: .atomic)
            } catch {
                if let previousExport { try previousExport.write(to: markdown, options: .atomic) }
                else { try RecordingFolder.removeFile(markdown) }
                throw error
            }
            meta.asrModel = modelId
            onTranscriptCommitted(meta.id)
            // Освободить ASR ДО сетевого LLM-шага (не держать ~3 ГБ Whisper).
            if let local = asr as? LocalASR { await local.shutdown() }

            await runInsights(&meta, transcript: transcript, folder: folder, metaURL: metaURL)

            meta.status = .ready
            guard writePreservingManualTitle(&meta, to: metaURL) else { return .storage }
            Log.pipeline.info("\(meta.id, privacy: .public): ready (\(transcript.segments.count) сегм., engine=\(self.modelId, privacy: .public))")
            return nil
        } catch {
            meta.status = failureStatus
            let saved = writePreservingManualTitle(&meta, to: metaURL)
            Log.pipeline.error("\(meta.id, privacy: .public): failed (engine=\(self.modelId, privacy: .public)) — \(error.localizedDescription, privacy: .public)")
            if let local = asr as? LocalASR { await local.shutdown() }
            return saved ? (error as? RecordingIssue ?? failure) : .storage
        }
    }

    /// Пользователь мог переименовать встречу вручную, пока шла обработка — не затирать свежий ручной заголовок.
    @discardableResult
    private func writePreservingManualTitle(_ meta: inout MeetingMeta, to url: URL) -> Bool {
        if let fresh = try? MeetingMeta.decoded(Data(contentsOf: url)), fresh.titleManual == true {
            meta.title = fresh.title
            meta.titleManual = true
        }
        do {
            try meta.write(to: url)
            return true
        } catch {
            Log.pipeline.error("meta.write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func speakers(in transcript: Transcript) -> Set<Speaker> {
        Set(transcript.segments.compactMap {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.speaker
        })
    }

    private func transcribeIfExists(_ asr: ASRClient, _ url: URL) async throws -> [TimedSegment] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard RecordingFolder.isRegular(url) else { throw RecordingIssue.storage }
        return try await asr.transcribe(fileURL: url)
    }

    /// LLM-инсайты: пишет insights.json + meta.title. Ошибка не роняет встречу.
    private func runInsights(_ meta: inout MeetingMeta, transcript: Transcript,
                             folder: URL, metaURL: URL) async {
        guard let gen = insightsGenerator, !transcript.segments.isEmpty else { return }
        meta.status = .summarizing
        let meetingId = meta.id   // копия, чтобы не захватывать inout в escaping-замыкании
        writePreservingManualTitle(&meta, to: metaURL)
        do {
            let insights = try await gen.generate(from: transcript, meetingId: meetingId)
            try insights.writeRegenerated(to: folder.appendingPathComponent("insights.json"))
            if meta.titleManual != true { meta.title = insights.title }
            Log.llm.info("\(meetingId, privacy: .public): insights ok (\(insights.actionPoints.count) action points)")
        } catch {
            Log.llm.error("Не удалось обновить конспект встречи")
        }
    }
}
