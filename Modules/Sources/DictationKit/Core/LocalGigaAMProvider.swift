import Foundation

// MARK: - ResponseCorrelator

/// Maps request id → continuation. Stale responses (unknown id) are silently discarded.
///
/// A reply can arrive while send is still suspended. Register first, then
/// retrieve the buffered reply or wait for it with the remaining deadline.
actor ResponseCorrelator {
    private var pending: [UInt64: CheckedContinuation<SidecarResponse, Error>] = [:]
    private var expected: Set<UInt64> = []
    private var early: [UInt64: SidecarResponse] = [:]

    /// Зарегистрировать намерение ждать ответа с этим id. Вызывать ДО send,
    /// чтобы deliver, пришедший до `await(id:)`, не дропался.
    func expect(id: UInt64) {
        expected.insert(id)
    }

    /// Отменить ожидание (например, send упал). Чистит early.
    func cancelExpect(id: UInt64) {
        expected.remove(id)
        early.removeValue(forKey: id)
    }

    func deliver(_ resp: SidecarResponse) {
        guard let id = resp.id else { return }  // unsolicited (Hello, Partial) — ignore for request flow
        if let cont = pending.removeValue(forKey: id) {
            expected.remove(id)
            cont.resume(returning: resp)
            return
        }
        if expected.contains(id) {
            // Caller ждёт этот id, но await ещё не успел зарегистрировать continuation —
            // сохраним до его прихода.
            early[id] = resp
            return
        }
        // Stale id без ожидания — silently ignore.
    }

    /// Wait for the response matching `id`, or throw TranscriptionError.timeout.
    func `await`(id: UInt64, timeout: TimeInterval) async throws -> SidecarResponse {
        // Failure can arrive between registering the request and awaiting it.
        guard expected.contains(id) else { throw TranscriptionError.sidecarNotRunning }
        if let resp = early.removeValue(forKey: id) {
            expected.remove(id)
            return resp
        }
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            // Schedule timeout.
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.expireIfPending(id: id)
            }
        }
    }

    private func expireIfPending(id: UInt64) {
        if let cont = pending.removeValue(forKey: id) {
            expected.remove(id)
            cont.resume(throwing: TranscriptionError.timeout)
        }
    }

    func failAll(_ error: Error) {
        for (_, c) in pending { c.resume(throwing: error) }
        pending.removeAll()
        expected.removeAll()
        early.removeAll()
    }
}

// MARK: - LocalGigaAMProvider

/// Реализация TranscriptionProvider, общающаяся с `golos-asr` sidecar
/// через stdin/stdout (JSON-lines) + отдельный pipe для PCM.
@MainActor
final class LocalGigaAMProvider: TranscriptionProvider {
    private let sidecarURL: URL
    private var process: Process?
    private var commands: SpeechCommandPipe?
    private var stdoutHandle: FileHandle?

    /// FIFO для аудио (Swift пишет → sidecar читает). Sidecar получает path через
    /// `--audio-path`, оба процесса открывают по нему свои концы.
    private var writer: AudioWriter?
    private var audioFifoPath: String?

    private var correlator = ResponseCorrelator()
    private var helloReceived = false
    private var launch = UUID()
    private var ready = false
    private var sessionOpen = false
    private var writeTail: Task<Void,Never>?
    var usable: Bool { process?.isRunning == true && helloReceived && ready }
    var onDisconnect: (() -> Void)?

    private let partialsContinuation: AsyncStream<String>.Continuation
    let partials: AsyncStream<String>

    private var samplesEnqueued: UInt64 = 0
    private var requestCounter: UInt64 = 0

    init(sidecarURL: URL = AppPaths.sidecarBinary) {
        self.sidecarURL = sidecarURL
        var cont: AsyncStream<String>.Continuation!
        self.partials = AsyncStream { c in cont = c }
        self.partialsContinuation = cont
    }

    deinit { partialsContinuation.finish() }

    func start(modelDir: URL) async throws {
        ready = false
        try spawnSidecarIfNeeded()
        let current = launch
        try await waitForHello(timeout: 5)
        // ONNX Runtime: graph optimizations + session creation для ~340MB модели
        // могут занимать десятки секунд (особенно холодный старт). 30s недостаточно.
        let resp = try await roundtrip(makeRequest: { id in
            .load(id: id, modelPath: modelDir.path)
        }, timeout: 120)
        switch resp {
        case .ready:
            guard current == launch, process?.isRunning == true else { throw TranscriptionError.sidecarNotRunning }
            ready = true
            return
        case .error(_, _, let msg): throw TranscriptionError.modelLoadFailed(msg)
        default: throw TranscriptionError.protocolError("unexpected after load: \(resp)")
        }
    }

    func beginSession(biasTerms: [String]) async throws {
        guard usable, !sessionOpen else { throw TranscriptionError.sidecarNotRunning }
        resetSampleCounter()
        let resp = try await roundtrip(makeRequest: { id in
            .beginSession(id: id, biasTerms: biasTerms)
        }, timeout: 5)
        guard case .sessionStarted = resp else {
            await shutdown()
            throw TranscriptionError.protocolError("expected session_started")
        }
        sessionOpen = true
    }

    /// Синхронный сброс счётчика сэмплов перед началом новой сессии.
    /// Вызывать ДО старта `beginSession` Task, иначе tap-данные могут попасть в feed
    /// раньше чем reset, и samplesEnqueued уйдёт в минус (ну или потеряет первый chunk).
    func resetSampleCounter() {
        samplesEnqueued = 0
    }

    func feed(samples: Data) throws {
        guard usable, sessionOpen, let w = writer else { throw TranscriptionError.sidecarNotRunning }
        guard samples.count.isMultiple(of: 2) else { throw TranscriptionError.audioUnavailable }
        samplesEnqueued += UInt64(samples.count / 2)  // Int16 → 2 байта на семпл
        let prior = writeTail
        writeTail = Task {
            await prior?.value
            await w.enqueue(samples)
        }
    }

    func flushSamples() async throws {
        guard let active = writer else { throw TranscriptionError.sidecarNotRunning }
        await writeTail?.value
        do { try await active.flush() }
        catch {
            if writer === active { await shutdown() }
            throw TranscriptionError.audioUnavailable
        }
        guard writer === active, usable else { throw TranscriptionError.sidecarNotRunning }
    }

    func finalize() async throws -> Transcript {
        let total = samplesEnqueued
        let resp = try await roundtrip(makeRequest: { id in
            .endSession(id: id, samplesTotal: total)
        }, timeout: 30)
        switch resp {
        case .final(_, let text, let ms):
            sessionOpen = false
            return Transcript(text: text, durationMs: ms)
        case .error(_, _, let msg):
            throw TranscriptionError.transcribeFailed(msg)
        default:
            throw TranscriptionError.protocolError("unexpected during finalize: \(resp)")
        }
    }

    func cancel() async {
        guard usable, sessionOpen else { return }
        let current = launch
        do {
            try await flushSamples()
            guard current == launch else { return }
            let total = samplesEnqueued
            let reply = try await roundtrip(makeRequest: { id in .cancel(id: id, samplesTotal: total) }, timeout: 2)
            guard case .cancelled = reply else {
                throw TranscriptionError.protocolError("expected cancelled")
            }
            sessionOpen = false
        } catch {
            // A failed reset cannot be followed by another utterance on the same FIFO.
            if current == launch { await shutdown() }
        }
    }

    func shutdown() async {
        let child = process
        let audio = writer
        let path = audioFifoPath
        let old = correlator
        ready = false
        helloReceived = false
        launch = UUID()
        sessionOpen = false
        let input = commands
        commands = nil
        process = nil
        writer = nil
        writeTail = nil
        audioFifoPath = nil
        stdoutHandle = nil
        if let path { unlink(path) }
        await old.failAll(TranscriptionError.sidecarNotRunning)
        await input?.close()
        await audio?.close()
        if let child { await SpeechProcess.finish(child) }
    }

    // MARK: Private

    private func nextRequestId() -> UInt64 {
        requestCounter &+= 1
        return requestCounter
    }

    /// Атомарно: выделить id → expect его в correlator → послать запрос → дождаться ответа.
    /// Закрывает race-окно, в котором sidecar успевал ответить ДО регистрации continuation.
    private func roundtrip(
        makeRequest: (UInt64) -> SidecarRequest,
        timeout: TimeInterval
    ) async throws -> SidecarResponse {
        let id = nextRequestId()
        let correlation = correlator
        let current = launch
        guard let commands, process?.isRunning == true else { throw TranscriptionError.sidecarNotRunning }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        await correlation.expect(id: id)
        do {
            guard current == launch else { throw TranscriptionError.sidecarNotRunning }
            try await commands.send(makeRequest(id), until: min(deadline, .now.advanced(by: .seconds(2))))
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw TranscriptionError.timeout }
            let interval = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            let reply = try await correlation.await(id: id, timeout: interval)
            guard current == launch else { throw TranscriptionError.sidecarNotRunning }
            return reply
        } catch {
            await correlation.cancelExpect(id: id)
            if current == launch { await shutdown() }
            if let failure = error as? SpeechCommandPipe.Failure {
                throw failure == .timeout ? TranscriptionError.timeout : TranscriptionError.sidecarNotRunning
            }
            throw error
        }
    }

    private func waitForHello(timeout: TimeInterval) async throws {
        let deadline = ContinuousClock.now.advanced(by:.seconds(timeout))
        let current = launch
        while !helloReceived {
            guard launch == current, process?.isRunning == true else { throw TranscriptionError.sidecarNotRunning }
            if ContinuousClock.now >= deadline {
                process?.terminate()
                throw TranscriptionError.timeout
            }
            try await Task.sleep(for:.milliseconds(15))
        }
        guard launch == current else { throw TranscriptionError.sidecarNotRunning }
    }

    private func spawnSidecarIfNeeded() throws {
        if process?.isRunning == true { return }

        // Аудио передаём через named FIFO. Раньше использовался pipe()+fd inheritance,
        // но macOS Process (NSTask) делает posix_spawn с POSIX_SPAWN_CLOEXEC_DEFAULT —
        // все fd кроме явно перечисленных в addinherit_np закрываются в child даже после
        // снятия FD_CLOEXEC. Process не даёт доступа к этому списку, поэтому
        // audio fd 3 в child всегда становился невалидным (EBADF). FIFO решает: оба
        // процесса открывают по path, fd-наследование не нужно.
        let fifoPath = NSTemporaryDirectory() + "golos-audio-\(UUID().uuidString).fifo"
        if mkfifo(fifoPath, 0o600) != 0 {
            throw TranscriptionError.sidecarNotRunning
        }
        // Открываем сразу, ДО запуска sidecar'а, иначе он сразу EOF получит.
        // O_RDWR не блокируется ожиданием reader'а (в отличие от O_WRONLY).
        let writeFd = open(fifoPath, O_RDWR)
        if writeFd < 0 {
            unlink(fifoPath)
            throw TranscriptionError.sidecarNotRunning
        }

        let proc = Process()
        proc.executableURL = sidecarURL
        proc.arguments = ["--audio-path", fifoPath]

        let stdin = Pipe()
        let stdout = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        // stderr → файл, НЕ pipe. onnxruntime (через ort) при создании сессии
        // выдаёт огромный flood в stderr. Раньше app дренировал его через
        // FileHandle.bytes.lines, но болтливая версия runtime переполняла pipe
        // быстрее, чем шёл дренаж → sidecar блокировался на write(stderr) и НЕ
        // отправлял Final → finalize висел 30s. Файл буферизуется ОС и не блокирует.
        let stderrLog = AppPaths.appSupport.appendingPathComponent("sidecar-stderr.log")
        FileManager.default.createFile(atPath: stderrLog.path, contents: nil)
        if let fh = try? FileHandle(forWritingTo: stderrLog) {
            proc.standardError = fh
        } else {
            proc.standardError = FileHandle.nullDevice
        }

        let input: SpeechCommandPipe
        do {
            input = try SpeechCommandPipe(stdin.fileHandleForWriting)
            try proc.run()
        } catch {
            close(writeFd)
            unlink(fifoPath)
            throw error
        }

        if let old = audioFifoPath { unlink(old) }
        let oldInput = commands
        let former = writer
        let priorCorrelation = correlator
        let current = UUID()
        let audio: AudioWriter
        do {
            audio = try AudioWriter(fd: writeFd) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.launch == current else { return }
                    self.onDisconnect?()
                    await self.shutdown()
                }
            }
        } catch {
            proc.terminate()
            unlink(fifoPath)
            throw error
        }
        launch = current
        correlator = ResponseCorrelator()
        writeTail = nil
        Task {
            await priorCorrelation.failAll(TranscriptionError.sidecarNotRunning)
            await oldInput?.close()
            await former?.close()
        }
        process = proc
        commands = input
        sessionOpen = false
        stdoutHandle = stdout.fileHandleForReading
        writer = audio
        audioFifoPath = fifoPath

        // Reset hello state for new process.
        helloReceived = false

        let outHandle = stdoutHandle!
        let partialsCont = partialsContinuation
        let correlator = self.correlator
        Task.detached { [weak self] in
            await Self.readResponseLoop(
                handle: outHandle,
                correlator: correlator,
                partials: partialsCont,
                onHello: { Task { @MainActor [weak self] in
                    guard let self, self.launch == current, self.process?.isRunning == true else { return }
                    self.helloReceived = true
                }}
            )
            await Task { @MainActor [weak self] in
                guard let self, self.launch == current else { return }
                self.helloReceived = false
                self.ready = false
                self.onDisconnect?()
                await self.shutdown()
                Log.sidecar.warning("sidecar closed unexpectedly")
            }.value
        }
        // stderr sidecar пишется напрямую в файл (sidecar-stderr.log) — отдельная
        // задача-дренаж не нужна и опасна (переполнение pipe блокировало sidecar).
    }

    private static func readResponseLoop(
        handle: FileHandle,
        correlator: ResponseCorrelator,
        partials: AsyncStream<String>.Continuation,
        onHello: @escaping () -> Void
    ) async {
        let decoder = JSONDecoder()
        do {
            for try await line in handle.bytes.lines {
                guard let data = line.data(using: .utf8) else { continue }
                do {
                    let resp = try decoder.decode(SidecarResponse.self, from: data)
                    if case .hello = resp {
                        onHello()
                    } else if case .partial(let text) = resp {
                        partials.yield(text)
                    } else {
                        await correlator.deliver(resp)
                    }
                } catch {
                    Log.sidecar.error("decode error: \(error.localizedDescription, privacy: .public) line=\(line, privacy: .private)")
                }
            }
        } catch {
            Log.sidecar.error("stdout read error: \(error.localizedDescription, privacy: .public)")
        }
    }
}
