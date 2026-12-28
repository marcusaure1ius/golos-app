import Foundation

/// Ленивый кеш поискового текста встреч: заголовок + insights + транскрипт,
/// нижний регистр. Строится по запросу, инвалидируется на reload библиотеки.
@MainActor
final class MeetingSearchIndex {
    private var cache: [URL: String] = [:]

    func invalidate() { cache.removeAll() }

    /// Объединённый поисковый текст встречи (кешируется по каталогу записи).
    func text(for id: String, root: URL? = nil) -> String {
        guard let dir = try? RecordingFolder.url(for: id, in: root ?? AppPaths.meetingsRoot) else { return "" }
        if let cached = cache[dir] { return cached }
        let meta = (try? RecordingFolder.read(dir.appendingPathComponent("meta.json")))
            .flatMap { try? MeetingMeta.decoded($0) }
        let insights = (try? RecordingFolder.read(dir.appendingPathComponent("insights.json")))
            .flatMap { try? MeetingInsights.decoded($0) }
        let transcript = (try? RecordingFolder.read(dir.appendingPathComponent("transcript.json")))
            .flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) }
        let text = Self.buildText(title: meta?.title, insights: insights, transcript: transcript)
        cache[dir] = text
        return text
    }

    /// Чистая сборка текста (тестируется без диска).
    static func buildText(title: String?, insights: MeetingInsights?, transcript: Transcript?) -> String {
        var parts: [String] = []
        if let title { parts.append(title) }
        if let insights {
            parts.append(insights.title)
            parts.append(insights.summary)
            parts.append(contentsOf: insights.actionPoints.map(\.text))
        }
        if let transcript {
            parts.append(contentsOf: transcript.segments.map(\.text))
        }
        return parts.joined(separator: " ").lowercased()
    }
}
