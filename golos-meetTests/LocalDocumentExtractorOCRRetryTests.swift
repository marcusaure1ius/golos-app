import Foundation
import AppKit
import PDFKit
import Testing
@testable import golos_meet

/// Issue #101: a transient Vision-OCR failure (CRImageReaderError / e5rtError /
/// timeouts — issue #56 class) must not abort the whole document import.
@MainActor
@Suite struct LocalDocumentExtractorOCRRetryTests {
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-retry-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func expectWaiters(_ count: Int, in slots: OCRCapacity) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while slots.waitingCount != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(slots.waitingCount == count)
    }

    @Test func sharedImageCanLoseOneReaderWithoutReusingTextAfterCompletion() async throws {
        let flights = OCRImageFlights()
        let (stream, stop) = AsyncStream<Void>.makeStream()
        defer { stop.finish() }
        func wait(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while await flights.waiting(for: "same") != count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(await flights.waiting(for: "same") == count)
        }
        let original = Task {
            try await flights.read("same") {
                for await _ in stream { break }
                try Task.checkCancellation()
                return "первый скан"
            }
        }
        try await wait(1)
        let second = Task { try await flights.read("same") { "не должно запускаться" } }
        try await wait(2)
        let different = try await flights.read("different") { "другой скан" }
        #expect(different == "другой скан")
        original.cancel()
        await #expect(throws: CancellationError.self) { _ = try await original.value }
        try await wait(1)
        stop.finish()
        #expect(try await second.value == "первый скан")
        try await wait(0)
        #expect(try await flights.read("same") { "новый результат" } == "новый результат")
    }

    @Test func concurrentUnrelatedScanJobsReturnAllThirtyTwoIndependentResults() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("пакет.png")
            try writePNG(url)
            let slots = OCRCapacity(4)
            let values = try await withThrowingTaskGroup(of: String.self) { group in
                for id in 0..<32 {
                    group.addTask {
                        let job = LocalDocumentExtractor(ocr: { _ in
                            Thread.sleep(forTimeInterval: 0.008)
                            return "scan-\(id)"
                        }, testCapacity: slots)
                        return try await job.extract(from: url).blocks.first?.text ?? ""
                    }
                }
                var texts = [String]()
                for try await text in group { texts.append(text) }
                return texts
            }
            #expect(Set(values) == Set((0..<32).map { "scan-\($0)" }))
            #expect(slots.waitingCount == 0)
        }
    }

    @Test func cancelledOrExpiredVisionWaitersNeverConsumeAnotherCallersSlot() async throws {
        let slots = OCRCapacity(1)
        try #require(slots.tryAcquire())
        let first = Task { try await slots.acquire(timeout: .seconds(4)) }
        try await expectWaiters(1, in: slots)
        let second = Task { try await slots.acquire(timeout: .seconds(4)) }
        try await expectWaiters(2, in: slots)
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: DocumentExtractionError.ocrTimedOut) {
            try await slots.acquire(timeout: .milliseconds(20))
        }
        #expect(slots.waitingCount == 1)
        #expect(!slots.tryAcquire())
        slots.release()
        try await second.value
        #expect(slots.waitingCount == 0)
        #expect(!slots.tryAcquire())
        slots.release()
        #expect(slots.tryAcquire())
        #expect(!slots.tryAcquire())
        slots.release()
    }

    @Test func cancellingDuringVisionHandoffNeitherLosesNorDuplicatesPermits() async throws {
        let slots = OCRCapacity(1)
        for _ in 0..<40 {
            try #require(slots.tryAcquire())
            let job = Task.detached {
                try await slots.acquire(timeout: .seconds(2))
                slots.release()
            }
            try await expectWaiters(1, in: slots)
            slots.release()
            job.cancel()
            do { try await job.value } catch is CancellationError {}
            try #require(slots.waitingCount == 0)
            try #require(slots.tryAcquire())
            try #require(!slots.tryAcquire())
            slots.release()
        }
    }

    /// Synthetic PDF: text pages carry a native text layer; scanned pages carry
    /// only a raster image, so `page.string` is empty.
    private func writePDF(_ url: URL, pages: Int, scannedPages: Set<Int>, text: String) throws {
        let data = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 800)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        for index in 0..<pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            if scannedPages.contains(index) {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 600,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                let image = NSImage(size: NSSize(width: 600, height: 600))
                image.addRepresentation(bitmap)
                image.draw(in: NSRect(x: 0, y: 150, width: 600, height: 600))
            } else {
                (text as NSString).draw(at: CGPoint(x: 40, y: 700),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.black])
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)
    }

    /// No localized description in userInfo: mirrors the raw Vision failure whose
    /// default description leaks the exception name to the UI.
    private nonisolated static func visionError() -> NSError {
        NSError(domain: "com.apple.TextRecognition", code: 1)
    }

    private func writePNG(_ url: URL) throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }

    @Test func finalWorkerUsesOneExistingAttemptOnlyAfterFailures() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.png")
            try writePNG(url)
            for fail in [false, true] {
                let normal = OCRCallCounter()
                let last = OCRCallCounter()
                let extractor = LocalDocumentExtractor(ocr: { _ in
                    normal.next()
                    if fail { throw Self.visionError() }
                    return "Первое чтение"
                }, retryPause: .zero, finalOCR: { _ in
                    last.next()
                    return "Резервное чтение"
                })
                let result = try await extractor.extract(from: url)
                #expect(result.blocks.first?.text == (fail ? "Резервное чтение" : "Первое чтение"))
                #expect(normal.count == (fail ? LocalDocumentExtractor.ocrAttempts - 1 : 1))
                #expect(last.count == (fail ? 1 : 0))
            }
        }
    }

    @Test func transientOCRFailureIsRetriedAndImportSucceeds() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.pdf")
            try writePDF(url, pages: 1, scannedPages: [], text: "Decision: launch in November")
            let counter = OCRCallCounter()
            let extractor = LocalDocumentExtractor(ocr: { _ in
                counter.next()
                if counter.count == 1 { throw Self.visionError() }
                return "Распознанная строка скана"
            }, retryPause: .milliseconds(5))
            let result = try await extractor.extract(from: url)
            #expect(counter.count == 2)
            let text = result.blocks.map(\.text).joined(separator: "\n")
            #expect(text.contains("Decision: launch in November"))
            #expect(text.contains("Распознанная строка скана"))
            #expect(result.blocks.map(\.location.page) == [1])
            #expect(result.warnings.isEmpty)
        }
    }

    @Test func persistentOCRFailureWithNativeTextImportsTextAndMarksPages() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Отчёт.pdf")
            try writePDF(url, pages: 2, scannedPages: [], text: "Pricing requirements draft")
            let counter = OCRCallCounter()
            let extractor = LocalDocumentExtractor(ocr: { _ in
                counter.next()
                throw Self.visionError()
            }, retryPause: .milliseconds(1))
            let result = try await extractor.extract(from: url)
            #expect(counter.count == 2 * LocalDocumentExtractor.ocrAttempts)
            let text = result.blocks.map(\.text).joined(separator: "\n")
            #expect(text.contains("Pricing requirements draft"))
            #expect(result.blocks.map(\.location.page) == [1, 2])
            #expect(result.warnings.contains {
                $0.contains("Страницы 1–2 не распознаны") && $0.contains("скан недоступен")
            })
            #expect(!result.warnings.contains { $0.contains("TextRecognition") || $0.contains("error 1") })
        }
    }

    @Test func persistentOCRFailureWithoutNativeTextThrowsRussianError() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.pdf")
            try writePDF(url, pages: 1, scannedPages: [0], text: "")
            let extractor = LocalDocumentExtractor(ocr: { _ in
                throw Self.visionError()
            }, retryPause: .milliseconds(1))
            do {
                _ = try await extractor.extract(from: url)
                Issue.record("Импорт должен упасть с честной русской ошибкой")
            } catch let error as DocumentExtractionError {
                #expect(error == .ocrUnavailable)
                #expect(error.localizedDescription == "Не удалось распознать скан страницы — повторите попытку.")
                #expect(!error.localizedDescription.contains("TextRecognition"))
            }
        }
    }

    @Test func failedScanImportStoresRussianMessageWithoutExceptionName() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.pdf")
            try writePDF(url, pages: 1, scannedPages: [0], text: "")
            let store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
            let project = try await store.createProject(name: "Проект")
            let extractor = LocalDocumentExtractor(ocr: { _ in
                throw Self.visionError()
            }, retryPause: .milliseconds(1))
            let importer = DocumentImporter(store: store, root: root.appendingPathComponent("library"),
                extract: { file, progress in try await extractor.extract(from: file, progress: progress) })
            do {
                _ = try await importer.importFile(id: UUID(), url: url, projectIDs: [project.id]) { _ in }
                Issue.record("Импорт должен упасть с честной русской ошибкой")
            } catch let error as DocumentExtractionError {
                #expect(error == .ocrUnavailable)
            }
            let attempts = try await store.importAttempts()
            let failed = try #require(attempts.first { $0.state == .failed })
            #expect(failed.message == "Не удалось распознать скан страницы — повторите попытку.")
            #expect(!failed.message.contains("TextRecognition"))
        }
    }

    @Test func rawFrameworkErrorsMapToRussianMessage() {
        let raw = Self.visionError()
        let message = DocumentImporter.userMessage(for: raw)
        #expect(message == "Не удалось импортировать документ. Проверьте файл и повторите попытку.")
        #expect(!message.contains("TextRecognition"))
        #expect(!message.contains("The operation couldn't be completed"))
        #expect(DocumentImporter.userMessage(for: DocumentExtractionError.ocrUnavailable)
            == "Не удалось распознать скан страницы — повторите попытку.")
        #expect(DocumentImporter.userMessage(for: DocumentExtractionError.fileTooLarge).contains("50 МБ"))
    }

    // MARK: Таймаут OCR-попытки (issue #101, дополнение пользователя от 15.11)

    /// A Vision engine that never returns (issue #56 on macOS 27) must not spin
    /// the import forever: every attempt is cut off by the injected timeout,
    /// the retry cycle runs, and the standalone scan ends in the honest Russian
    /// failure instead of an endless spinner.
    @Test func hangingOCREngineTimesOutAndThrowsRussianError() async throws {
        let stalled = DispatchSemaphore(value: 0)
        defer { for _ in 0..<LocalDocumentExtractor.maxConcurrentOCRCalls { stalled.signal() } }
        try await withFolder { root in
            let url = root.appendingPathComponent("excalidraw.png")
            try writePNG(url)
            let counter = OCRCallCounter()
            let startedAt = Date()
            let extractor = LocalDocumentExtractor(
                ocr: { _ in
                    counter.next()
                    // Stay blocked until the test has observed all timeouts.
                    stalled.wait()
                    return "никогда не вернётся"
                },
                retryPause: .milliseconds(5),
                attemptTimeout: .milliseconds(100))
            do {
                _ = try await extractor.extract(from: url)
                Issue.record("Импорт должен упасть с честной русской ошибкой после таймаутов")
            } catch let error as DocumentExtractionError {
                #expect(error == .ocrUnavailable)
                #expect(error.localizedDescription == "Не удалось распознать скан страницы — повторите попытку.")
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            #expect(elapsed < 10)
            #expect(counter.count == LocalDocumentExtractor.ocrAttempts)
        }
    }

    /// Same hang over a PDF with a native text layer: after the timeouts the
    /// import degrades to the native text and marks the page honestly.
    @Test func hangingOCREngineOnPDFFallsBackToNativeTextAndMarksPage() async throws {
        let stalled = DispatchSemaphore(value: 0)
        defer { for _ in 0..<LocalDocumentExtractor.maxConcurrentOCRCalls { stalled.signal() } }
        try await withFolder { root in
            let url = root.appendingPathComponent("Отчёт.pdf")
            try writePDF(url, pages: 1, scannedPages: [], text: "Pricing requirements draft")
            let counter = OCRCallCounter()
            let startedAt = Date()
            let extractor = LocalDocumentExtractor(
                ocr: { _ in
                    counter.next()
                    stalled.wait()
                    return ""
                },
                retryPause: .milliseconds(5),
                attemptTimeout: .milliseconds(100))
            let result = try await extractor.extract(from: url)
            let elapsed = Date().timeIntervalSince(startedAt)
            #expect(elapsed < 10)
            #expect(counter.count == LocalDocumentExtractor.ocrAttempts)
            let text = result.blocks.map(\.text).joined(separator: "\n")
            #expect(text.contains("Pricing requirements draft"))
            #expect(result.warnings.contains {
                $0.contains("Страница 1 не распознана") && $0.contains("скан недоступен")
            })
            #expect(!result.warnings.contains { $0.contains("TextRecognition") || $0.contains("error 1") })
        }
    }

    /// A timed-out attempt is an ordinary failure: after the first attempt
    /// outlives the injected timeout and then errors, the retry still runs and
    /// the import succeeds.
    @Test func timedOutAttemptIsRetriedAndImportSucceeds() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.pdf")
            try writePDF(url, pages: 1, scannedPages: [], text: "Decision: launch in November")
            let counter = OCRCallCounter()
            let extractor = LocalDocumentExtractor(
                ocr: { _ in
                    counter.next()
                    if counter.count == 1 {
                        // First attempt outlives the injected timeout; when it
                        // eventually fails, the result must be dropped silently.
                        Thread.sleep(forTimeInterval: 0.5)
                        throw Self.visionError()
                    }
                    return "Распознанная строка скана"
                },
                retryPause: .milliseconds(5),
                attemptTimeout: .milliseconds(100))
            let result = try await extractor.extract(from: url)
            #expect(counter.count == 2)
            let text = result.blocks.map(\.text).joined(separator: "\n")
            #expect(text.contains("Decision: launch in November"))
            #expect(text.contains("Распознанная строка скана"))
            #expect(result.warnings.isEmpty)
        }
    }

    @Test func importingIdenticalBytesCanRepairPartialPDFWithoutReplacingCitations() async throws {
        try await withFolder { root in
            let pdf = root.appendingPathComponent("Согласование.pdf")
            try writePDF(pdf, pages: 3, scannedPages: [1], text: "Native 327")
            let storage = root.appendingPathComponent("storage")
            let store = ProjectStore(url: root.appendingPathComponent("db.sqlite"))
            let project = try await store.createProject(name: "Пилот")
            let system = OCRCapacity(1)
            try #require(system.tryAcquire())
            let calls = OCRCallCounter()
            let extractor = LocalDocumentExtractor(ocr: { _ in
                calls.next()
                return "Номер скана 6137"
            }, retryPause: .zero, attemptTimeout: .milliseconds(100), testCapacity: system)
            let worker = DocumentImporter(store: store, root: storage) { url, progress in
                try await extractor.extract(from: url, progress: progress)
            }
            let first = try await worker.importFile(id: UUID(), url: pdf, projectIDs: [project.id]) { _ in }
            let original = try #require(try await store.documents().first)
            let version = original.currentVersion
            let source = EmbeddingSourceKey(kind: .document, externalID: first.documentID.uuidString)
            let stamp = try await store.observeEmbeddingSource(source)
            try await store.activateEmbeddingModel(EmbeddingIndexModel(id: "repair-check", dimensions: 3))
            let beforeRepair = try #require(try await store.claimEmbeddingJob())
            let native = try await store.chunks(for: version.id)
            let scope = KnowledgeSearchScope.project(project.id)
            let catalog = try await store.knowledgeSearchCatalog(scope: scope)
            let origin = try #require(catalog.sources.first { $0.document?.id == version.id })
            let quoted = try #require(native.first { $0.location.page == 3 })
            let meetings = root.appendingPathComponent("events")
            let reader = KnowledgeSearchSourceReader(store: store, meetingsRoot: meetings, documentsRoot: storage)
            let note = ProjectMemoryHistoryService(store: store, meetingsRoot: meetings, documentsRoot: storage)
            let hit = KnowledgeSearchHit(source: origin, chunk: quoted, model: catalog.model, scope: scope,
                                         matchedWords: true, matchedMeaning: false, fileStamp: try await reader.identity(origin))
            let epoch = try await store.noteOwnershipEpoch()
            let receipt = try await note.saveNote(projectID: project.id, hit: hit, ownership: epoch,
                                                  kind: .decision, text: "Важное условие на странице 3")
            let savedID = try #require(receipt.eventIDs.first)
            let oldLease = try await note.begin(projectID: project.id, producerKey: "reload", hits: [hit])
            #expect(!version.warnings.isEmpty && native.count == 2 && calls.count == 0)
            // A second failure must never erase the native layer or its index.
            _ = try await worker.importFile(id: UUID(), url: pdf, projectIDs: [], targetID: first.documentID) { _ in }
            #expect(try await store.documents() == [original])
            #expect(try await store.observeEmbeddingSource(source) == stamp)
            system.release()
            let retry = try await worker.importFile(id: UUID(), url: pdf, projectIDs: [], targetID: first.documentID) { _ in }
            #expect(retry.reused && retry.documentID == first.documentID)
            let documents = try await store.documents()
            let recovered = try #require(documents.first)
            #expect(recovered.projectIDs == [project.id])
            #expect(documents.count == 1 && recovered.versionCount == 1)
            #expect(recovered.currentVersion.id == version.id && recovered.currentVersion.relativePath == version.relativePath)
            #expect(recovered.currentVersion.warnings.isEmpty)
            let updated = try await store.chunks(for: version.id)
            #expect(updated.contains { $0.text.contains("6137") && $0.location.page == 2 })
            #expect(updated.filter { $0.text.contains("Native 327") }.count == 2)
            #expect(native.allSatisfy { old in updated.contains { $0.id == old.id && $0.text == old.text && $0.location == old.location } })
            #expect(try await store.observeEmbeddingSource(source) == stamp)
            #expect(try await store.noteOwnershipEpoch() != epoch)
            #expect(updated.starts(with: native))
            #expect(try await store.updateEmbeddingProgress(beforeRepair, completed: beforeRepair.job.total) == false)
            // A live operation must be re-authorized. A completed note tied to
            // identical bytes on page 3 must remain readable and correctable.
            await #expect(throws: KnowledgeSearchError.sourceChanged) { try await store.validateKnowledgeSearchHit(hit) }
            await #expect(throws: ProjectMemoryError.stale) { try await store.validateMemoryLease(oldLease) }
            let heads = try await note.heads(projectID: project.id)
            #expect(heads.heads.first?.entry.evidenceState == .current)
            let citation = try #require(try await note.provenance(eventID: savedID).sources.first)
            try await store.validateMemoryPanelSource(citation)
            let opened = try await reader.read(citation.readerHit(), includePDF: true)
            #expect(opened.pdf != nil && opened.chunks.contains(quoted))
            _ = try await note.beginCorrection(eventID: savedID, intentID: UUID())
            let lease = try #require(try await store.claimEmbeddingJob())
            #expect(lease.snapshot.chunks == updated)
            let hits = try await store.knowledgeLexicalSearch(expression: "6137", scope: .project(project.id))
            #expect(hits.compactMap(\.chunk.location.page).sorted() == [1, 2, 3])
            #expect(try await store.knowledgeLexicalSearch(expression: "6137", scope: .project(UUID())).isEmpty)
            let oldFile = try await worker.fileURL(for: version)
            let currentFile = try await worker.fileURL(for: recovered.currentVersion)
            #expect(oldFile == currentFile)
            let attempts = calls.count
            _ = try await worker.importFile(id: UUID(), url: pdf, projectIDs: [project.id]) { _ in }
            #expect(calls.count == attempts)
            #expect(try await store.chunks(for: version.id) == updated)
        }
    }

    @Test func partialScanRetryOnlyFillsTheMissingPagesAndKeepsRemainingWarnings() async throws {
        try await withFolder { root in
            let file = root.appendingPathComponent("Договор.pdf")
            try writePDF(file, pages: 4, scannedPages: [1, 2], text: "Native 7183")
            let store = ProjectStore(url: root.appendingPathComponent("project.sqlite"))
            let storage = root.appendingPathComponent("knowledge")
            let firstPass = LocalDocumentExtractor(ocr: { _ in throw Self.visionError() }, retryPause: .zero)
            let first = DocumentImporter(store: store, root: storage) { url, callback in
                try await firstPass.extract(from: url, progress: callback)
            }
            let saved = try await first.importFile(id: UUID(), url: file, projectIDs: []) { _ in }
            let version = try #require(try await store.documents().first?.currentVersion)
            #expect(PDFScanGaps(version.warnings).native == [1, 4])
            #expect(PDFScanGaps(version.warnings).missing == [2, 3])
            let nextPass = LocalDocumentExtractor(ocr: { _ in "Восстановлено 2246" }, retryPause: .zero)
            let retry = DocumentImporter(store: store, root: storage) { url, callback in
                try await nextPass.extract(from: url, retryingPages: [2], progress: callback)
            }
            let second = try await retry.importFile(id: UUID(), url: file, projectIDs: []) { _ in }
            #expect(second.documentID == saved.documentID)
            let middle = try #require(try await store.documents().first?.currentVersion)
            #expect(PDFScanGaps(middle.warnings).native == [1, 4])
            #expect(PDFScanGaps(middle.warnings).missing == [3])
            let lastPass = LocalDocumentExtractor(ocr: { _ in "Прочитано 2247" }, retryPause: .zero)
            let final = DocumentImporter(store: store, root: storage) { url, callback in
                try await lastPass.extract(from: url, progress: callback)
            }
            _ = try await final.importFile(id: UUID(), url: file, projectIDs: []) { _ in }
            let chunks = try await store.chunks(for: version.id)
            #expect(chunks.inPageOrder.compactMap(\.location.page) == [1, 1, 2, 3, 4, 4])
            #expect(chunks.filter { $0.location.page == 2 }.map(\.text) == ["Восстановлено 2246"])
            #expect(try await store.documents().first?.currentVersion.warnings.isEmpty == true)
        }
    }

    @Test func oneFileCannotExhaustTheNextFilesLocalVisionSlots() async throws {
        let stalled = DispatchSemaphore(value: 0)
        let firstBudget = LocalDocumentExtractor.maxConcurrentOCRCalls
        defer { for _ in 0..<firstBudget { stalled.signal() } }
        try await withFolder { root in
            let url = root.appendingPathComponent("Серия.png")
            try writePNG(url)
            let counter = OCRCallCounter()
            let system = OCRCapacity(firstBudget + 1)
            let extractor = LocalDocumentExtractor(ocr: { _ in
                counter.next()
                if counter.count <= firstBudget { stalled.wait(); return "Старый результат" }
                return "Полезный текст"
            }, retryPause: .zero, attemptTimeout: .milliseconds(150), testCapacity: system)
            await #expect(throws: DocumentExtractionError.ocrUnavailable) {
                try await extractor.extract(from: url)
            }
            #expect(counter.count == firstBudget)
            let retry = try await extractor.extract(from: url)
            #expect(retry.blocks.first?.text == "Полезный текст")
            #expect(counter.count == firstBudget + 1)
            // The blocked calls still count toward the real global limit.
            try await system.acquire(timeout: .seconds(1))
            #expect(!system.tryAcquire())
            system.release()
        }
    }

    @Test func queuedScanCanStartWhenAnEarlierWorkerReturnsJustAfterItsDeadline() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Скан.png")
            try writePNG(url)
            let system = OCRCapacity(1)
            try #require(system.tryAcquire())
            let calls = OCRCallCounter()
            let extractor = LocalDocumentExtractor(ocr: { _ in
                calls.next()
                return "Принято со склада"
            }, retryPause: .zero, attemptTimeout: .milliseconds(600), testCapacity: system)
            // A real Vision worker still holds its permit when its client times out.
            // Free that permit after the client's deadline, as in the 32-scan run.
            // Do not observe the short-lived waiter from MainActor. Rendering
            // other tests' PDFs there can take longer than this entire scenario.
            let holder = Task.detached {
                defer { system.release() }
                let deadline = ContinuousClock.now + .seconds(2)
                while system.waitingCount == 0 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(2))
                }
                try #require(system.waitingCount == 1)
                try await Task.sleep(for: .milliseconds(660))
                #expect(calls.count == 0)
            }
            defer { holder.cancel() }
            let result = try await extractor.extract(from: url)
            try await holder.value
            #expect(result.blocks.map(\.text) == ["Принято со склада"])
            #expect(calls.count == 1)
            #expect(system.waitingCount == 0)
            try #require(system.tryAcquire())
            system.release()
        }
    }

    @Test func aSaturatedVisionServiceConsumesOneWaitingBudgetForTheEntirePDF() async throws {
        try await withFolder { root in
            let url = root.appendingPathComponent("Длинный отчёт.pdf")
            try writePDF(url, pages: 4, scannedPages: [], text: "Native contract")
            let system = OCRCapacity(1)
            try #require(system.tryAcquire())
            let counter = OCRCallCounter()
            let progress = OCRCallCounter()
            let extractor = LocalDocumentExtractor(ocr: { _ in
                counter.next()
                return "Текст скана"
            }, retryPause: .zero, attemptTimeout: .milliseconds(100), testCapacity: system)
            // Release after the first page falls back. A fresh file can use
            // that slot. The abandoned PDF must not resume OCR page by page.
            let result = try await extractor.extract(from: url) { current, _ in
                if current == 1 {
                    progress.next()
                    if progress.count == 1 { system.release() }
                }
            }
            #expect(counter.count == 0)
            #expect(result.blocks.count == 4)
            #expect(result.blocks.allSatisfy { $0.text.contains("Native contract") })
            #expect(result.warnings.contains { $0.contains("Страницы 1–4 не распознаны") })
            #expect(system.waitingCount == 0)
            let fresh = try await extractor.extract(from: url)
            #expect(fresh.warnings.isEmpty && fresh.blocks.allSatisfy { $0.text.contains("Текст скана") })
            #expect(counter.count == 4)
        }
    }

    /// The hung page-1 attempts keep their in-flight slots forever, so page 2
    /// must fail fast instead of piling up more abandoned Vision calls: this is
    /// what keeps a persistently broken Vision (#56) from pinning an unbounded
    /// number of dispatch threads.
    @Test func persistentlyHungVisionOnMultiPagePDFStopsAfterSlotCap() async throws {
        let stalled = DispatchSemaphore(value: 0)
        defer { for _ in 0..<LocalDocumentExtractor.maxConcurrentOCRCalls { stalled.signal() } }
        try await withFolder { root in
            let url = root.appendingPathComponent("Сканы.pdf")
            try writePDF(url, pages: 2, scannedPages: [], text: "Pricing requirements draft")
            let counter = OCRCallCounter()
            let startedAt = Date()
            let extractor = LocalDocumentExtractor(
                ocr: { _ in
                    counter.next()
                    stalled.wait()
                    return ""
                },
                retryPause: .milliseconds(5),
                attemptTimeout: .milliseconds(100))
            let result = try await extractor.extract(from: url)
            let elapsed = Date().timeIntervalSince(startedAt)
            #expect(elapsed < 10)
            #expect(counter.count == LocalDocumentExtractor.maxConcurrentOCRCalls)
            let text = result.blocks.map(\.text).joined(separator: "\n")
            #expect(text.contains("Pricing requirements draft"))
            #expect(result.warnings.contains {
                $0.contains("Страницы 1–2 не распознаны") && $0.contains("скан недоступен")
            })
        }
    }
}

private final class OCRCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() { lock.lock(); defer { lock.unlock() }; value += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
