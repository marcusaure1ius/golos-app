import Foundation

private extension Character {
    /// Кириллица: основной блок U+0400–U+04FF (включая «ё») и
    /// дополнение U+0500–U+052F.
    var isCyrillic: Bool {
        guard let value = unicodeScalars.first?.value else { return false }
        return (0x0400...0x04FF).contains(value) || (0x0500...0x052F).contains(value)
    }
}

/// Explicit research adapter (issue #94). No application screen discovers
/// a checkout or starts dsh from a preference. The unified chat uses the
/// approved project-aware transport, including for generated summaries.
final class DshAgentRuntime: Sendable {
    enum DshError: LocalizedError {
        case invalidResponse
        case timedOut
        var errorDescription: String? {
            switch self {
            case .invalidResponse: "Не удалось получить полный ответ агента."
            case .timedOut: "Агент не ответил за пять минут. Запрос остановлен."
            }
        }
    }

    /// Каталог спайка dsh: node_modules, dsh-patch.yml, .dsh-home/profiles/golos.
    let root: URL

    init?(root: URL?) {
        guard let root,
              FileManager.default.fileExists(atPath: root.appendingPathComponent("dsh-patch.yml").path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("node_modules").path)
        else { return nil }
        self.root = root
    }

    /// Чистая функция для тестов: argv запуска без шелла (инъекции исключены).
    func buildArguments(question: String) -> [String] {
        ["npx", "--no-install", "@deepseek-ai/dsh", "headless", "--patch", "./dsh-patch.yml", question]
    }

    /// Максимальная длина преамбулы, которую можно безопасно обрезать (#103):
    /// длинная «преамбула» скорее содержательный ответ, её не трогаем.
    private static let maxPreambleLength = 200

    /// Обрезает ведущую английскую служебную преамбулу модели (#103):
    /// «I have enough grounded material. Here's the answer…» до первого
    /// markdown-заголовка (`#` в начале строки) или первого кириллического
    /// символа. Обрезаем только если преамбула короче 200 символов и граница
    /// найдена; иначе возвращаем ответ как есть (не рискуем содержимым).
    static func stripLeadingPreamble(_ answer: String) -> String {
        guard let boundary = firstContentBoundary(in: answer) else { return answer }
        let preambleStart = answer.startIndex
        let distance = answer.distance(from: preambleStart, to: boundary)
        guard distance < maxPreambleLength else { return answer }
        return String(answer[boundary...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Первый индекс, с которого начинается содержимое: заголовок markdown
    /// (`#` в начале строки) или кириллический символ. nil — границы нет
    /// (ответ целиком ASCII без заголовков) — тогда ничего не обрезаем.
    private static func firstContentBoundary(in answer: String) -> String.Index? {
        var atLineStart = true
        for index in answer.indices {
            let character = answer[index]
            if atLineStart, character == "#" {
                return index
            }
            if character.isCyrillic {
                return index
            }
            atLineStart = character.isNewline
        }
        return nil
    }

    /// Задаёт вопрос агенту и возвращает финальный ответ (stdout процесса).
    /// Ждёт ЗАВЕРШЕНИЯ процесса, гоняясь с таймаутом 5 минут: ответ, готовый
    /// раньше, возвращается сразу; по таймауту процесс останавливается и
    /// бросается `.timedOut` (частичный ответ молча не возвращается).
    func ask(_ question: String, apiKey: String) async throws -> String {
        try Task.checkCancellation()
        guard !apiKey.isEmpty else { throw LLMError.noAPIKey }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = buildArguments(question: question)
        process.currentDirectoryURL = root
        let allowed = Set(["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"])
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["npm_config_offline"] = "true"
        environment["OPENROUTER_API_KEY"] = apiKey
        process.environment = environment

        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        // Child errors can echo entire messages, user paths or credentials.
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        async let output: Data? = Task.detached(priority: .utility) {
            try? stdout.fileHandleForReading.readToEnd()
        }.value
        let waiter = Task.detached(priority: .utility) { process.waitUntilExit() }
        let watchdog = Task { () -> Bool in
            do { try await Task.sleep(for: .seconds(300)) } catch { return false }
            guard !Task.isCancelled, process.isRunning else { return false }
            process.terminate()
            return true
        }
        // Отмена вызывающей задачи (стоп в чате) останавливает процесс dsh:
        // иначе облачный вызов продолжал бы тратить токены после видимой отмены.
        _ = await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        watchdog.cancel()

        try Task.checkCancellation()
        if await watchdog.value { throw DshError.timedOut }
        let bytes = await output
        try Task.checkCancellation()
        return try Self.validatedOutput(bytes, status: process.terminationStatus, apiKey: apiKey)
    }

    static func validatedOutput(_ output: Data?, status: Int32, apiKey: String) throws -> String {
        guard status == 0, let output, let answer = String(data: output, encoding: .utf8),
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !apiKey.isEmpty, !answer.contains(apiKey) else { throw DshError.invalidResponse }
        // Второй уровень защиты от английской преамбулы модели (#103):
        // системная инструкция в dsh-профиле — основной слой, этот фильтр
        // страхует чат, если модель всё же начала с мета-фразы.
        return Self.stripLeadingPreamble(answer)
    }
}
