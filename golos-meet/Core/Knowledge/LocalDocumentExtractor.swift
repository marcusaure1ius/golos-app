import Foundation
import AppKit
import PDFKit
import Vision
import CoreML
import os
import ImageIO
import CryptoKit
import WorkspaceKit

nonisolated enum DocumentExtractionError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case fileTooLarge
    case invalidDocument
    case lockedPDF
    case tooManyPages
    case noText
    case ocrUnavailable
    case ocrTimedOut

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext): return "Формат .\(ext) пока не поддерживается."
        case .fileTooLarge: return "Файл больше 50 МБ. Разделите его на несколько документов."
        case .invalidDocument: return "Не удалось прочитать документ. Проверьте, что файл открывается."
        case .lockedPDF: return "PDF защищён паролем. Импортируйте копию без пароля."
        case .tooManyPages: return "В PDF больше 500 страниц. Разделите его на части."
        case .noText: return "В документе не найден текст, доступный для индексации."
        case .ocrUnavailable: return "Не удалось распознать скан страницы — повторите попытку."
        case .ocrTimedOut: return "Распознавание текста не завершилось за отведённое время — повторите попытку."
        }
    }
}

typealias OCRWork = @Sendable (CGImage) throws -> String
typealias AsyncOCRWork = @Sendable (CGImage) async throws -> String

private nonisolated enum OCRWorker: Sendable {
    case blocking(OCRWork)
    case native(AsyncOCRWork)
}

/// Blocking framework work must not occupy Swift's cooperative executor.
/// A separate serial queue preserves this actor's ordering; other extractor
/// instances still run independently. No global OCR lock.
private nonisolated final class DocumentExtractionExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "com.golos.meet.document-extraction", qos: .utility)
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { [self] in job.runSynchronously(on: asUnownedSerialExecutor()) }
    }
}

/// Resume-once guard for one bounded OCR attempt: the timeout timer, the
/// abandoned Vision call and task cancellation race to resume the same
/// continuation; only the first wins, later arrivals are dropped (issue #101,
/// user addition of 15.11).
private nonisolated final class OCRAttemptGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, any Error>?
    private var finished = false

    /// Install the continuation. If the gate already finished (cancellation
    /// raced ahead of the attempt), resume immediately with `CancellationError`.
    func start(_ continuation: CheckedContinuation<String, any Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resume(returning text: String) { finish { $0.resume(returning: text) } }
    func resume(throwing error: any Error) { finish { $0.resume(throwing: error) } }

    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func finish(_ resume: (CheckedContinuation<String, any Error>) -> Void) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        finished = true
        lock.unlock()
        if let continuation { resume(continuation) }
    }
}

/// A queued OCR request suspends its task rather than parking an extraction
/// thread. Only the actual Vision worker releases a permit, even if its caller
/// already timed out. The process-wide queue and per-file cap stay independent.
nonisolated final class OCRCapacity: Sendable {
    private typealias Slot = CheckedContinuation<Void, any Error>
    private struct State: Sendable {
        var available: Int
        var waiting: [(UUID, Slot)] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    init(_ limit: Int) {
        state = OSAllocatedUnfairLock(initialState: State(available: limit))
    }

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    func tryAcquire() -> Bool {
        state.withLock { state in
            guard state.available > 0 else { return false }
            state.available -= 1
            return true
        }
    }

    func acquire(timeout: Duration) async throws {
        try Task.checkCancellation()
        if tryAcquire() { return }
        let id = UUID()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            fail(id, with: DocumentExtractionError.ocrTimedOut)
        }
        defer { timer.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (slot: Slot) in
                let immediate: Result<Void, any Error>? = state.withLock { state in
                    // Registration races with both the timer and cancellation.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    guard ContinuousClock.now < deadline else { return .failure(DocumentExtractionError.ocrTimedOut) }
                    if state.available > 0 {
                        state.available -= 1
                        return .success(())
                    }
                    state.waiting.append((id, slot))
                    return nil
                }
                if let immediate { slot.resume(with: immediate) }
            }
        } onCancel: { self.fail(id, with: CancellationError()) }

        // A release can win the lock just before cancellation or timeout.
        // If this task cannot use that permit, hand it on to the next waiter.
        if Task.isCancelled || ContinuousClock.now >= deadline {
            release()
            try Task.checkCancellation()
            throw DocumentExtractionError.ocrTimedOut
        }
    }

    private func fail(_ id: UUID, with error: any Error) {
        let slot = state.withLock { state -> Slot? in
            guard let index = state.waiting.firstIndex(where: { $0.0 == id }) else { return nil }
            return state.waiting.remove(at: index).1
        }
        slot?.resume(throwing: error)
    }

    func release() {
        let next = state.withLock { state -> Slot? in
            if !state.waiting.isEmpty { return state.waiting.removeFirst().1 }
            state.available += 1
            return nil
        }
        next?.resume()
    }
}

/// A batch can contain the same scan from several folders. Compiling a new
/// Vision model for each copy concurrently can evict its own system resources.
/// Only requests for identical bytes with the default engine and timeout can
/// join. No completed text, URLs or project references survive a flight.
actor OCRImageFlights {
    private typealias Waiter = CheckedContinuation<String, any Error>
    private struct Flight {
        let token: UUID
        let task: Task<Void, Never>
        var readers: [UUID: Waiter]
    }
    private var flights: [String: Flight] = [:]

    func waiting(for digest: String) -> Int { flights[digest]?.readers.count ?? 0 }

    func read(_ digest: String, work: @escaping @Sendable () async throws -> String) async throws -> String {
        let id = UUID()
        try Task.checkCancellation()
        let text: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                if flights[digest] != nil {
                    flights[digest]?.readers[id] = waiter
                    return
                }
                let token = UUID()
                let task = Task {
                    let result: Result<String, any Error>
                    do { result = .success(try await work()) }
                    catch { result = .failure(error) }
                    guard flights[digest]?.token == token else { return }
                    let finished = flights.removeValue(forKey: digest)
                    finished?.readers.values.forEach { $0.resume(with: result) }
                }
                flights[digest] = Flight(token: token, task: task, readers: [id: waiter])
            }
        } onCancel: {
            Task { await self.leave(digest, id: id) }
        }
        try Task.checkCancellation()
        return text
    }

    private func leave(_ digest: String, id: UUID) {
        guard let waiter = flights[digest]?.readers.removeValue(forKey: id) else { return }
        if flights[digest]?.readers.isEmpty == true { flights.removeValue(forKey: digest)?.task.cancel() }
        waiter.resume(throwing: CancellationError())
    }
}

/// File parsing and OCR are serialized per instance off the main actor. No network dependency.
/// OCR runs with retries: Vision on macOS 27 fails transiently (CRImageReaderError,
/// e5rtError, timeouts — issue #56); a fresh request usually succeeds. Retries and
/// the pause between them run on this actor's private executor, never the
/// cooperative pool. Each attempt is additionally bounded by a timeout
/// (issue #101, user addition of 15.11): a persistently hung Vision call must
/// end in the honest failure state, not an endless spinner.
actor LocalDocumentExtractor {
    private nonisolated let extractionExecutor = DocumentExtractionExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { extractionExecutor.asUnownedSerialExecutor() }

    static let maximumBytes = 50 * 1024 * 1024
    static let ocrAttempts = 3
    static let ocrRetryPause: Duration = .milliseconds(300)
    static let ocrAttemptTimeout: Duration = .seconds(30)
    /// In-flight OCR calls per file. Attempts stay sequential, so the cap
    /// only fills with calls abandoned mid-hang: it keeps a persistently hung
    /// engine from pinning an unbounded number of dispatch threads while still
    /// giving each retry a real chance to run.
    static let maxConcurrentOCRCalls = 3
    /// Process-wide cap for built-in Vision calls, well under libdispatch's
    /// dispatch-thread soft limit. Even timed-out calls keep their permit
    /// until the underlying worker has returned.
    static let maxInFlightSystemOCRCalls = 12
    private nonisolated static let systemOCRCapacity = OCRCapacity(maxInFlightSystemOCRCalls)

    private nonisolated static let scans = OCRImageFlights()
    private let sharedScans: Bool
    private nonisolated let ocr: OCRWorker
    private nonisolated let finalOCR: OCRWorker
    private nonisolated let retryPause: Duration
    private nonisolated let attemptTimeout: Duration
    private nonisolated let systemLimit: OCRCapacity?
    /// A worker can finish shortly after its client's deadline. Do not expire
    /// every queued file at that same instant. Share this bounded handoff
    /// allowance across all pages and retries without extending a Vision call.
    private var capacityWait: Duration {
        attemptTimeout + min(attemptTimeout / 2, .seconds(5))
    }
    /// Each extract call owns its budget, including when actor reentrancy
    /// lets a second document start while the first one is still waiting.
    private struct FileBudget {
        let slots = OCRCapacity(LocalDocumentExtractor.maxConcurrentOCRCalls)
        var remainingWait: Duration
        var exhausted = false
    }
    private struct CapacityExhausted: Error {}
    /// Blocking Vision calls run here, off the cooperative pool and off this
    /// actor's executor. Concurrent so a hung abandoned attempt (it cannot be
    /// cancelled) never blocks the next retry from actually running.
    private nonisolated let ocrQueue = DispatchQueue(label: "com.golos.meet.document-ocr", qos: .utility, attributes: .concurrent)

    init(ocr: OCRWork? = nil, retryPause: Duration? = nil, attemptTimeout: Duration? = nil,
         testCapacity: OCRCapacity? = nil, finalOCR: AsyncOCRWork? = nil) {
        self.sharedScans = ocr == nil && finalOCR == nil && retryPause == nil && attemptTimeout == nil
        self.ocr = ocr.map(OCRWorker.blocking) ?? .native { try await Self.systemOCR($0) }
        self.finalOCR = finalOCR.map(OCRWorker.native) ?? ocr.map(OCRWorker.blocking)
            ?? .native { try await Self.systemOCR($0, preferCPU: true) }
        self.systemLimit = ocr == nil ? Self.systemOCRCapacity : testCapacity
        self.retryPause = retryPause ?? Self.ocrRetryPause
        self.attemptTimeout = attemptTimeout ?? Self.ocrAttemptTimeout
    }

    /// If a compiled accelerator resource is missing, new automatic Vision
    /// requests may keep reusing that same broken resource. On the last
    /// bounded attempt prefer CPU wherever the request actually supports it.
    nonisolated static func systemOCR(_ image: CGImage, preferCPU: Bool = false) async throws -> String {
        // A fresh Swift Vision request also creates a new processing session.
        // A legacy VNImageRequestHandler could reuse a purged ANE resource
        // for every retry, even after selecting CPU for the final attempt.
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["ru-RU", "en-US"].map { Locale.Language(identifier: $0) }
        request.automaticallyDetectsLanguage = true
        if preferCPU {
            for (stage, devices) in request.supportedComputeStageDevices {
                for case let .cpu(cpu) in devices {
                    request.setComputeDevice(.cpu(cpu), for: stage)
                    break
                }
            }
        }
        let results = try await request.perform(on: image)
        return results.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// Collapse consecutive page numbers so warnings stay readable.
    nonisolated static func pageRanges(_ pages: [Int]) -> [(Int, Int)] {
        let sorted = pages.sorted()
        var ranges: [(Int, Int)] = []
        for page in sorted {
            if let last = ranges.last, last.1 == page - 1 { ranges[ranges.count - 1].1 = page }
            else { ranges.append((page, page)) }
        }
        return ranges
    }

    func extract(from url: URL, excluding workspace: URL? = nil, retryingPages: Set<Int>? = nil,
                 progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> ExtractedDocument {
        try Task.checkCancellation()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber,
              size.intValue <= Self.maximumBytes else { throw DocumentExtractionError.fileTooLarge }
        let data: Data
        if let workspace {
            // Temporary attachments and watched folders are mutable. Use the
            // verified handle's bytes rather than mapping the user's live file.
            do {
                data = try WorkspaceStorage.documentData(at: url, excluding: workspace, maximumBytes: Self.maximumBytes)
            } catch CocoaError.fileReadTooLarge {
                throw DocumentExtractionError.fileTooLarge
            } catch {
                if WorkspaceStorage.isHistory(url, at: workspace) { throw DocumentImportError.privateHistory }
                throw error
            }
        } else {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        guard data.count <= Self.maximumBytes else { throw DocumentExtractionError.fileTooLarge }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var blocks: [ExtractedTextBlock]
        var warnings: [String] = []
        var pdfScanText = [Int: String]()
        switch url.pathExtension.lowercased() {
        case "txt", "md", "markdown", "csv", "json", "tsv":
            guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16) else { throw DocumentExtractionError.invalidDocument }
            blocks = [ExtractedTextBlock(text: text)]
        case "docx":
            // AppKit's local Office Open XML importer; no conversion service.
            let text = try NSAttributedString(data: data,
                options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
                documentAttributes: nil).string
            blocks = text.components(separatedBy: .newlines).enumerated().compactMap { i, text in
                text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil :
                    ExtractedTextBlock(text: text, location: .init(paragraph: i + 1))
            }
            warnings.append("Для DOCX проиндексирован текст документа; текст внутри встроенных изображений не извлечён.")
        case "pdf":
            guard let pdf = PDFDocument(data: data) else { throw DocumentExtractionError.invalidDocument }
            guard !pdf.isLocked else { throw DocumentExtractionError.lockedPDF }
            guard pdf.pageCount <= 500 else { throw DocumentExtractionError.tooManyPages }
            blocks = []
            var budget = FileBudget(remainingWait: capacityWait)
            var gaps = PDFScanGaps()
            for i in 0..<pdf.pageCount {
                try Task.checkCancellation()
                progress?(i, pdf.pageCount)
                if let retryingPages, !retryingPages.contains(i + 1) {
                    progress?(i + 1, pdf.pageCount)
                    continue
                }
                guard let page = pdf.page(at: i) else { throw DocumentExtractionError.invalidDocument }
                let native = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                var text = native
                var ocrFailed = false
                // A nonempty text layer can contain only a footer over a scanned page.
                // OCR the rendered page as well; keep native text and append only new lines.
                do {
                    guard !budget.exhausted else { throw CapacityExhausted() }
                    let image = page.thumbnail(of: NSSize(width: 1800, height: 2400), for: .mediaBox)
                    guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        throw DocumentExtractionError.invalidDocument
                    }
                    let recognized = try await recognize(cgImage, budget: &budget)
                    text = Self.merging(native: native, recognized: recognized)
                    if !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        pdfScanText[i + 1] = String(text.dropFirst(native.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Retries already ran in recognize(). A persistent Vision failure
                    // must not abort the whole import (issue #101): degrade to the
                    // native text layer and mark the page honestly.
                    if error is CapacityExhausted { budget.exhausted = true }
                    ocrFailed = true
                    if native.isEmpty { gaps.missing.insert(i + 1) }
                    else { gaps.native.insert(i + 1) }
                }
                if !text.isEmpty { blocks.append(.init(text: text, location: .init(page: i + 1))) }
                else if !ocrFailed { warnings.append("На странице \(i + 1) не найден текст.") }
                progress?(i + 1, pdf.pageCount)
            }
            warnings.append(contentsOf: gaps.warnings)
            // Nothing recoverable anywhere: report the honest Russian reason
            // instead of the English Vision exception.
            if blocks.isEmpty, !gaps.pages.isEmpty {
                throw DocumentExtractionError.ocrUnavailable
            }
        case "png", "jpg", "jpeg", "tif", "tiff", "heic":
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 3000,
                  ] as CFDictionary) else { throw DocumentExtractionError.invalidDocument }
            progress?(0, 1)
            do {
                let text: String
                if sharedScans {
                    text = try await Self.scans.read(hash) { try await self.readImage(image) }
                } else {
                    text = try await readImage(image)
                }
                blocks = [ExtractedTextBlock(text: text, location: .init(page: 1))]
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A standalone scan has no native layer to fall back to; retries
                // already ran, so the user gets the honest Russian reason.
                throw DocumentExtractionError.ocrUnavailable
            }
            progress?(1, 1)
        default:
            throw DocumentExtractionError.unsupportedFormat(url.pathExtension.lowercased())
        }
        try Task.checkCancellation()
        blocks = blocks.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blocks.isEmpty else { throw DocumentExtractionError.noText }
        return ExtractedDocument(title: url.deletingPathExtension().lastPathComponent,
                                 contentHash: hash, blocks: blocks, warnings: warnings, pdfScanText: pdfScanText)
    }

    /// Match whole lines across layers, one occurrence at a time. Preserve punctuation,
    /// case and OCR-only repetitions: partial matches can be different facts/table cells.
    nonisolated static func merging(native: String, recognized: String) -> String {
        func key(_ text: String) -> String {
            text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        var nativeOccurrences: [String: Int] = [:]
        for line in native.components(separatedBy: .newlines) {
            let normalized = key(line)
            if !normalized.isEmpty { nativeOccurrences[normalized, default: 0] += 1 }
        }
        var result = native
        for line in recognized.components(separatedBy: .newlines) {
            let candidate = key(line)
            guard !candidate.isEmpty else { continue }
            if let remaining = nativeOccurrences[candidate], remaining > 0 {
                nativeOccurrences[candidate] = remaining - 1
            } else {
                result += (result.isEmpty ? "" : "\n") + line
            }
        }
        return result
    }

    private func readImage(_ image: CGImage) async throws -> String {
        var budget = FileBudget(remainingWait: capacityWait)
        return try await recognize(image, budget: &budget)
    }

    /// Retry transient OCR failures on this actor's private executor (issue #101,
    /// pattern from #57): Vision on macOS 27 fails intermittently, so a short
    /// pause and a fresh request usually recover. Cancellation is never retried.
    /// Every attempt is bounded by `attemptTimeout` (issue #101, 15.11): a hung
    /// attempt counts as a failure and enters the ordinary retry cycle.
    private func recognize(_ image: CGImage, budget: inout FileBudget) async throws -> String {
        try Task.checkCancellation()
        var lastError: Error = DocumentExtractionError.ocrUnavailable
        for attempt in 1...Self.ocrAttempts {
            do {
                try Task.checkCancellation()
                let work = attempt == Self.ocrAttempts ? finalOCR : ocr
                let text = try await boundedOCR(image, budget: &budget, ocr: work)
                try Task.checkCancellation()
                return text
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CapacityExhausted {
                throw error
            } catch {
                lastError = error
                if attempt < Self.ocrAttempts {
                    try await Task.sleep(for: retryPause)
                }
            }
        }
        throw lastError
    }

    /// One OCR attempt raced against `attemptTimeout`. The blocking call runs on
    /// `ocrQueue`; when the timer fires first the attempt fails with
    /// `.ocrTimedOut` and the Vision call is abandoned — it cannot be cancelled,
    /// so its result is dropped by the gate when it eventually returns.
    /// Waiting for a free process-wide slot has a separate cumulative
    /// deadline for the whole file. It must never multiply by page count.
    private func boundedOCR(_ image: CGImage, budget: inout FileBudget, ocr: OCRWorker) async throws -> String {
        let slots = budget.slots
        guard slots.tryAcquire() else { throw CapacityExhausted() }
        if let systemLimit, !systemLimit.tryAcquire() {
            let start = ContinuousClock.now
            do {
                guard budget.remainingWait > .zero else { throw CapacityExhausted() }
                try await systemLimit.acquire(timeout: budget.remainingWait)
                budget.remainingWait -= start.duration(to: .now)
            } catch {
                slots.release()
                try Task.checkCancellation()
                throw CapacityExhausted()
            }
        }
        let gate = OCRAttemptGate()
        let timer = DispatchWorkItem { gate.resume(throwing: DocumentExtractionError.ocrTimedOut) }
        return try await withTaskCancellationHandler {
            defer { timer.cancel() }
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                gate.start(continuation)
                ocrQueue.asyncAfter(deadline: .now() + Self.dispatchInterval(attemptTimeout), execute: timer)
                let finish: @Sendable (Result<String, Error>?) -> Void = { [gate, slots, systemLimit] result in
                    // The underlying worker has returned. Hand the permits
                    // back before waking a new attempt, even after timeout.
                    slots.release()
                    systemLimit?.release()
                    switch result {
                    case .success(let text): gate.resume(returning: text)
                    case .failure(let error): gate.resume(throwing: error)
                    case nil: break
                    }
                }
                switch ocr {
                case .blocking(let run):
                    ocrQueue.async {
                        finish(gate.isFinished ? nil : Result { try run(image) })
                    }
                case .native(let run):
                    Task.detached(priority: .utility) {
                        guard !gate.isFinished else { finish(nil); return }
                        do { finish(.success(try await run(image))) }
                        catch { finish(.failure(error)) }
                    }
                }
            }
        } onCancel: {
            gate.resume(throwing: CancellationError())
        }
    }

    private nonisolated static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
