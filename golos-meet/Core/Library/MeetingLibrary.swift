import Foundation
import Combine

/// Read-model встреч: сканирует каталог `meetings/`, декодирует `meta.json`,
/// вычисляет эффективный статус, лениво читает транскрипт по запросу деталей.
@MainActor
final class MeetingLibrary: ObservableObject {
    @Published private(set) var summaries: [MeetingSummary] = []
    private(set) var hasScanned = false
    private let root: URL
    private let searchIndex = MeetingSearchIndex()

    init(root: URL) { self.root = root }
    convenience init() { self.init(root: AppPaths.meetingsRoot) }

    func transcriptIdentity(for id: String) -> String? {
        try? KnowledgeSearchSourceReader.transcriptIdentity(id, in: root)
    }

    func reload() {
        searchIndex.invalidate()
        summaries = MeetingLibrary.scan(root: root)
        hasScanned = true
    }

    /// Поисковый текст встречи (через ленивый индекс; root — как у библиотеки).
    func searchText(for id: String) -> String { searchIndex.text(for: id, root: root) }

    /// Есть ли у встречи дорожка `base.<ext>` хотя бы в одном расширении.
    static func hasTrack(_ bases: [String], extensions exts: [String], in dir: URL) -> Bool {
        return bases.contains { base in
            exts.contains { RecordingFolder.isRegular(dir.appendingPathComponent("\(base).\($0)")) }
        }
    }

    /// Чистое сканирование каталога встреч (тестируется на временной папке).
    static func scan(root: URL) -> [MeetingSummary] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [MeetingSummary] = []
        for dir in entries {
            guard let attributes = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  attributes.isDirectory == true, attributes.isSymbolicLink == false else { continue }
            let id = dir.lastPathComponent
            let meta = (try? RecordingFolder.read(dir.appendingPathComponent("meta.json")))
                .flatMap { try? MeetingMeta.decoded($0) }
            // Аудио есть в несжатом (.wav) или lossless архивном (.caf FLAC, #129) виде.
            let hasAudio = MeetingLibrary.hasTrack(["mic", "system"], extensions: ["wav", "caf"], in: dir)
            let hasTranscript = RecordingFolder.isRegular(dir.appendingPathComponent("transcript.json"))
            let hasInsights = RecordingFolder.isRegular(dir.appendingPathComponent("insights.json"))
            guard meta != nil || hasAudio || hasTranscript else { continue }
            let summary = MeetingSummary.make(folderId: id, meta: meta, hasAudio: hasAudio,
                                              hasTranscript: hasTranscript, hasInsights: hasInsights,
                                              hasArchivedAudio: meta?.archivedAudio == true)
            // Отброшенные (короче порога) не листим вовсе — папка на диске остаётся.
            guard summary.status != .discarded else { continue }
            result.append(summary)
        }
        return result.sorted { $0.startedAt > $1.startedAt }
    }

    /// Use the same root as the transcript, including isolated UI test profiles.
    /// A recording can still be listened to on its page before transcription,
    /// or after a failed attempt. A chat cue always requires a ready transcript.
    func audioPlayer(for id: String, requireReady: Bool = true) -> MeetingPlayer? {
        guard summaries.contains(where: {
            $0.id == id && $0.hasAudio && (requireReady ? $0.status == .ready : $0.status != .recording)
        }),
              let folder = try? RecordingFolder.url(for: id, in: root) else { return nil }
        let player = MeetingPlayer(folder: folder)
        return player.hasAudio ? player : nil
    }

    /// Ленивая загрузка транскрипта встречи.
    nonisolated func transcript(for id: String) -> Transcript? {
        guard let dir = try? RecordingFolder.url(for: id, in: root) else { return nil }
        let url = dir.appendingPathComponent("transcript.json")
        guard let data = try? RecordingFolder.read(url) else { return nil }
        return try? JSONDecoder().decode(Transcript.self, from: data)
    }

    /// Ленивая загрузка инсайтов встречи.
    func insights(for id: String) -> MeetingInsights? {
        guard let dir = try? RecordingFolder.url(for: id, in: root) else { return nil }
        let url = dir.appendingPathComponent("insights.json")
        guard let data = try? RecordingFolder.read(url) else { return nil }
        return try? MeetingInsights.decoded(data)
    }

    /// Сегменты расшифровки для контекста агента (#94): в отличие от
    /// `transcript(for:)` ошибка чтения/декодирования не глушится —
    /// агент обязан показать честный сбой в потоке, а не притворную пустоту.
    func transcriptSegments(for id: String) throws -> [TranscriptSegment] {
        let url = try RecordingFolder.url(for: id, in: root).appendingPathComponent("transcript.json")
        let data = try RecordingFolder.read(url)
        return try JSONDecoder().decode(Transcript.self, from: data).segments
    }
}
