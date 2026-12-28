import Foundation
import Darwin
import os

/// A recording ID names exactly one directory inside its library. Validate
/// it before reading a stored reference or changing any recording on disk.
nonisolated enum RecordingFolder {
    static func url(for id: String, in root: URL) throws -> URL {
        guard root.isFileURL, id != ".", id != "..", !id.contains("/"), !id.contains("\0"),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let dir = root.appendingPathComponent(id, isDirectory: true)
        if let type = try fileType(dir), type != S_IFDIR { throw CocoaError(.fileReadInvalidFileName) }
        return dir
    }

    // Inspect the directory entry itself. fileExists follows symlinks and
    // reports a dangling link as missing. Both outcomes are unsafe for edits.
    private static func fileType(_ url: URL) throws -> mode_t? {
        var entry = stat()
        if lstat(url.path, &entry) == 0 { return entry.st_mode & S_IFMT }
        if errno == ENOENT { return nil }
        throw CocoaError(.fileReadUnknown)
    }

    static func isRegular(_ url: URL) -> Bool {
        (try? fileType(url)) == S_IFREG
    }

    static func read(_ url: URL) throws -> Data {
        guard isRegular(url) else { throw CocoaError(.fileReadInvalidFileName) }
        return try Data(contentsOf: url)
    }

    // Validate the complete set before touching either speaker's files.
    static func validate(at dir: URL) throws {
        guard try fileType(dir) == S_IFDIR else { throw CocoaError(.fileReadInvalidFileName) }
        for name in ["mic.wav", "system.wav", "mic.caf", "system.caf",
                     "meta.json", "transcript.json", "transcript.md", "insights.json"] {
            if let type = try fileType(dir.appendingPathComponent(name)), type != S_IFREG {
                throw CocoaError(.fileReadInvalidFileName)
            }
        }
    }

    /// Track and temporary-file cleanup must never recurse into a directory.
    static func removeFile(_ url: URL) throws {
        guard let type = try fileType(url) else { return }
        guard type == S_IFREG, Darwin.unlink(url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

/// Мутации встречи на диске: удаление папки, переименование, отметка action point.
/// Отдельно от read-model `MeetingLibrary` (тот только читает). После вызова
/// вызывающий сам делает `library.reload()`.
@MainActor
enum MeetingStore {
    /// Удаляет папку встречи целиком. Несуществующая папка — не ошибка.
    static func delete(id: String, root: URL? = nil) throws {
        let dir = try RecordingFolder.url(for: id, in: root ?? AppPaths.meetingsRoot)
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
        KnowledgeIndexEvents.post(.removedMeeting(id))
        Log.pipeline.info("delete: \(id, privacy: .public)")
    }

    /// Ставит ручной заголовок и флаг `titleManual` (LLM его больше не трогает).
    static func rename(id: String, title: String, root: URL? = nil) throws {
        let metaURL = try RecordingFolder.url(for: id, in: root ?? AppPaths.meetingsRoot).appendingPathComponent("meta.json")
        var meta = try MeetingMeta.decoded(RecordingFolder.read(metaURL))
        meta.title = title
        meta.titleManual = true
        try meta.write(to: metaURL)
    }

    /// Тоггл выполнения одного action point в insights.json (по id).
    static func setActionPointDone(id: String, actionPointId: UUID, done: Bool,
                                   root: URL? = nil) throws {
        let url = try RecordingFolder.url(for: id, in: root ?? AppPaths.meetingsRoot).appendingPathComponent("insights.json")
        var insights = try MeetingInsights.decoded(RecordingFolder.read(url))
        var points = insights.actionPoints
        guard let idx = points.firstIndex(where: { $0.id == actionPointId }) else { return }
        points[idx].done = done
        insights = MeetingInsights(meetingId: insights.meetingId, llmModel: insights.llmModel,
                                   generatedAt: insights.generatedAt, title: insights.title,
                                   summary: insights.summary, actionPoints: points,
                                   schemaVersion: insights.schemaVersion)
        try insights.write(to: url)
    }
}
