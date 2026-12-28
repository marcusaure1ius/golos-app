import Foundation
import DictationKit
import os

/// Источник транскрипции по файлу. Абстракция для подмены в тестах пайплайна.
protocol ASRClient {
    /// Транскрибировать WAV целиком, вернуть сегменты с таймкодами.
    func transcribe(fileURL: URL) async throws -> [TimedSegment]
}

/// Накопитель байтов из stdout/stderr sidecar.
/// Доступ строго сериализован (вызывается с приватной очереди `readabilityHandler`),
/// поэтому `@unchecked Sendable` безопасен.
private nonisolated final class LineAccumulator: @unchecked Sendable {
    private var buffer = Data()

    /// Добавить порцию байтов, вернуть все завершённые строки (без `\n`).
    func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            lines.append(line)
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        return lines
    }
}

/// Клиент вендоренного `golos-asr` sidecar для batch-режима.
/// Один процесс: hello → load → (transcribe_file)* → shutdown.
actor LocalASR: ASRClient {
    private let sidecarURL: URL
    private let engine: ASREngine
    private let modelPath: URL
    private var process: Process?
    private var generation = UUID()
    private var commands: SpeechCommandPipe?
    private var stdout: FileHandle?
    private var stderr: FileHandle?
    private var pending: [UInt64: CheckedContinuation<SidecarResponse, Error>] = [:]
    private var helloWaiter: CheckedContinuation<Void, Error>?
    private var helloReceived = false
    private var terminated = false
    private var counter: UInt64 = 0

    init(sidecarURL: URL, engine: ASREngine, modelPath: URL) {
        self.sidecarURL = sidecarURL
        self.engine = engine
        self.modelPath = modelPath
    }

    /// Удобный инициализатор по пользовательскому выбору модели.
    @MainActor static func forChoice(_ c: ASRModelChoice) -> LocalASR {
        LocalASR(sidecarURL: AppPaths.sidecarBinary, engine: c.engine, modelPath: c.modelPath)
    }

    /// Поднять процесс и загрузить модель.
    func start() async throws {
        if process != nil { await shutdown() }
        try spawn()
        try await waitHello(timeout: 5)
        let resp = try await roundtrip(timeout: 180) { .load(id: $0, modelPath: modelPath.path, kind: engine) }
        switch resp {
        case .ready:
            Log.asr.info("модель загружена: engine=\(self.engine.rawValue, privacy: .public)")
            return
        case .error(_, _, let m):
            Log.asr.error("загрузка модели провалилась: \(m, privacy: .public)")
            throw ASRError.modelLoadFailed(m)
        default:
            Log.asr.error("неожиданный ответ после load: \(String(describing: resp), privacy: .public)")
            throw ASRError.protocolError("after load: \(resp)")
        }
    }

    func transcribe(fileURL: URL) async throws -> [TimedSegment] {
        if process == nil || terminated { try await start() }
        let name = fileURL.lastPathComponent
        Log.asr.info("transcribe \(name, privacy: .public): старт")
        do {
            let resp = try await roundtrip(timeout: 3600) { .transcribeFile(id: $0, path: fileURL.path) }
            switch resp {
            case .segments(_, let segs, let ms):
                Log.asr.info("transcribed \(name, privacy: .public): \(segs.count) segs in \(ms)ms")
                return segs
            case .error(_, _, let m):
                Log.asr.error("transcribe \(name, privacy: .public) failed: \(m, privacy: .public)")
                throw ASRError.transcribeFailed(m)
            default:
                Log.asr.error("неожиданный ответ после transcribe_file (\(name, privacy: .public)): \(String(describing: resp), privacy: .public)")
                throw ASRError.protocolError("after transcribe_file: \(resp)")
            }
        } catch {
            Log.asr.error("transcribe \(name, privacy: .public) прерван: \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    func shutdown() async {
        if let c = helloWaiter { helloWaiter = nil; c.resume(throwing: ASRError.sidecarNotRunning) }
        let input = commands
        commands = nil
        generation = UUID()
        helloReceived = false
        terminated = true
        // Снимаем readabilityHandler'ы — иначе фоновые источники продолжат жить.
        stdout?.readabilityHandler = nil; stdout = nil
        stderr?.readabilityHandler = nil; stderr = nil
        let proc = process
        process = nil
        for (_, c) in pending { c.resume(throwing: ASRError.sidecarNotRunning) }
        pending.removeAll()
        await input?.close()
        if let proc { await SpeechProcess.finish(proc) }
    }

    // MARK: private
    private func next() -> UInt64 { counter &+= 1; return counter }

    private func roundtrip(timeout: TimeInterval,
                           _ make: (UInt64) -> SidecarRequest) async throws -> SidecarResponse {
        let id = next()
        guard let commands, process?.isRunning == true, !terminated else { throw ASRError.sidecarNotRunning }
        let request = make(id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(min(2.0, timeout)))
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            await self?.expire(id)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                // Install the receiver before a fast helper can respond.
                pending[id] = cont
                Task {
                    do { try await commands.send(request, until: deadline) }
                    catch { self.writeFailed(id, error) }
                }
            }
        } onCancel: {
            Task { await self.writeFailed(id, CancellationError()) }
        }
    }

    private func writeFailed(_ id: UInt64, _ error: Error) {
        guard let c = pending.removeValue(forKey: id) else { return }
        if error is CancellationError { c.resume(throwing: error) }
        else if (error as? SpeechCommandPipe.Failure) == .timeout { c.resume(throwing: ASRError.timeout) }
        else { c.resume(throwing: ASRError.sidecarNotRunning) }
    }

    private func expire(_ id: UInt64) {
        if let c = pending.removeValue(forKey: id) { c.resume(throwing: ASRError.timeout) }
    }

    private func deliver(_ resp: SidecarResponse, generation: UUID) {
        guard self.generation == generation, !terminated else { return }
        if case .hello = resp {
            helloReceived = true
            if let c = helloWaiter { helloWaiter = nil; c.resume() }
            return
        }
        guard let id = resp.id, let c = pending.removeValue(forKey: id) else { return }
        c.resume(returning: resp)
    }

    /// Процесс sidecar умер — завершаем все ожидающие continuations с ошибкой,
    /// чтобы они не висели до своего (длинного) таймаута.
    private func handleTermination(generation: UUID) {
        guard self.generation == generation, !terminated else { return }
        terminated = true
        if !pending.isEmpty || helloWaiter != nil {
            Log.asr.error("sidecar завершился преждевременно (ожидало \(self.pending.count) запросов)")
        }
        if let c = helloWaiter { helloWaiter = nil; c.resume(throwing: ASRError.sidecarNotRunning) }
        let waiters = pending
        pending.removeAll()
        for (_, c) in waiters { c.resume(throwing: ASRError.sidecarNotRunning) }
    }

    private func waitHello(timeout: TimeInterval) async throws {
        if helloReceived { return }
        guard !terminated else { throw ASRError.sidecarNotRunning }
        let current = generation
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            await self?.expireHello(generation: current)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            helloWaiter = cont
        }
    }

    private func expireHello(generation: UUID) {
        guard generation == self.generation else { return }
        if let c = helloWaiter { helloWaiter = nil; c.resume(throwing: ASRError.timeout) }
    }

    private func spawn() throws {
        let current = UUID()
        generation = current
        helloReceived = false
        let proc = Process()
        proc.executableURL = sidecarURL
        proc.arguments = []          // batch-режим: без --audio-path
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Смерть процесса должна немедленно провалить ожидающие continuations.
        proc.terminationHandler = { [weak self] _ in
            Task { await self?.handleTermination(generation: current) }
        }

        let input = try SpeechCommandPipe(inPipe.fileHandleForWriting)
        try proc.run()
        Log.asr.info("sidecar запущен: engine=\(self.engine.rawValue, privacy: .public) model=\(self.modelPath.lastPathComponent, privacy: .private)")
        process = proc
        terminated = false
        commands = input

        // Неблокирующее чтение stdout: readabilityHandler вызывается на приватной
        // фоновой очереди, не занимая кооперативный пул Swift Concurrency (иначе
        // блокирующие read() голодают actor и continuations не резолвятся).
        let outHandle = outPipe.fileHandleForReading
        stdout = outHandle
        let outAcc = LineAccumulator()
        let dec = JSONDecoder()
        outHandle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }   // EOF
            for line in outAcc.append(data) {
                guard let resp = try? dec.decode(SidecarResponse.self, from: line) else { continue }
                Task { await self?.deliver(resp, generation: current) }
            }
        }

        // stderr → Log.sidecar.debug, тоже неблокирующе и построчно.
        let errHandle = errPipe.fileHandleForReading
        stderr = errHandle
        let errAcc = LineAccumulator()
        errHandle.readabilityHandler = { h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            for line in errAcc.append(data) {
                let s = String(decoding: line, as: UTF8.self)
                Log.sidecar.debug("\(s, privacy: .private)")
            }
        }
    }
}
