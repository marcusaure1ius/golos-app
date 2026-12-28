import Foundation

nonisolated struct DocumentVersion: Sendable, Identifiable, Equatable {
    let id: UUID
    let documentID: UUID
    let contentHash: String
    let relativePath: String
    let originalName: String
    let importedAt: Date
    let warnings: [String]
    let chunkCount: Int
}

/// Older libraries persist PDF coverage as localized ranges in the warning
/// array. Decode only that format and preserve unrelated warnings verbatim.
nonisolated struct PDFScanGaps {
    var native = Set<Int>()
    var missing = Set<Int>()
    var other: [String] = []
    var pages: Set<Int> { native.union(missing) }

    init(_ warnings: [String] = []) {
        for warning in warnings {
            let parts = warning.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, ["Страница", "Страницы"].contains(parts[0]),
                  parts[2].hasPrefix("не распознан"), parts[2].contains("(скан недоступен)")
            else { other.append(warning); continue }
            let limits = parts[1].split(separator: "–", omittingEmptySubsequences: false)
            guard (1...2).contains(limits.count), let lower = Int(limits[0]), let upper = Int(limits[limits.count - 1]),
                  lower > 0, upper <= 500, lower <= upper else { other.append(warning); continue }
            if warning.contains("текстовый слой") { native.formUnion(lower...upper) }
            else { missing.formUnion(lower...upper) }
        }
    }

    var warnings: [String] {
        func grouped(_ numbers: Set<Int>, _ suffix: String) -> [String] {
            LocalDocumentExtractor.pageRanges(numbers.sorted()).map { start, end in
                let prefix = start == end ? "Страница \(start) не распознана" : "Страницы \(start)–\(end) не распознаны"
                return prefix + " (скан недоступен)" + suffix
            }
        }
        return other + grouped(native, ". Доступен только текстовый слой, содержимое изображений может отсутствовать.")
            + grouped(missing, ".")
    }
}

nonisolated struct LibraryDocument: Sendable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let currentVersion: DocumentVersion
    let versionCount: Int
    let projectIDs: Set<UUID>
}

nonisolated enum DocumentImportState: String, Sendable, Equatable {
    case queued, copying, extracting, indexing, saving, completed, failed, cancelled, interrupted
    var isTerminal: Bool { [.completed, .failed, .cancelled, .interrupted].contains(self) }
    var title: String {
        switch self {
        case .queued: return "В очереди"
        case .copying: return "Копирую файл"
        case .extracting: return "Извлекаю текст и выполняю OCR"
        case .indexing: return "Сохраняю фрагменты"
        case .saving: return "Сохраняю версию"
        case .completed: return "Готово"
        case .failed: return "Ошибка импорта"
        case .cancelled: return "Отменено"
        case .interrupted: return "Импорт прерван"
        }
    }
    var order: Int {
        switch self {
        case .queued: return 0
        case .copying: return 1
        case .extracting: return 2
        case .indexing: return 3
        case .saving: return 4
        default: return 5
        }
    }
}

nonisolated struct DocumentImportAttempt: Sendable, Identifiable, Equatable {
    let id: UUID
    let filename: String
    let targetID: UUID?
    let state: DocumentImportState
    let message: String
    let createdAt: Date
}

nonisolated struct DocumentImportProgress: Sendable {
    var state: DocumentImportState
    var completed: Int? = nil
    var total: Int? = nil
}

nonisolated struct DocumentImportResult: Sendable {
    let documentID: UUID
    let reused: Bool
}

nonisolated enum DocumentImportError: LocalizedError {
    case missingDocument, invalidRecord, unsafePath, privateHistory
    var errorDescription: String? {
        switch self {
        case .missingDocument: return "Документ больше не доступен. Обновите библиотеку."
        case .invalidRecord: return "Не удалось прочитать данные документа. Предыдущая версия сохранена."
        case .unsafePath: return "Недопустимый путь к копии документа."
        case .privateHistory: return "Файл с историей чатов и задач «Голоса» пропущен. Выбери другой документ."
        }
    }
}
