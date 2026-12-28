import Foundation
import CryptoKit

/// Writes only to private staging files. After a restart the prefix is part of
/// the same size and SHA-256 check as the new bytes. An interrupted download
/// never changes a file that a running recogniser might be reading.
enum SpeechModelTransfer {
    enum Failure: Error, Equatable { case invalidContent, invalidRange, unsafeLocation }
    typealias Report = @Sendable (ModelDownloadProgress) -> Void

    static func install(_ model: ModelDescriptor, in folder: URL,
                        configuration: URLSessionConfiguration = .ephemeral,
                        report: @escaping Report = { _ in }) async throws {
        let fm = FileManager.default
        try Task.checkCancellation()
        guard !model.files.isEmpty else { throw Failure.invalidContent }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw Failure.unsafeLocation
        }
        let total = model.files.compactMap(\.sizeBytes).reduce(0, +)
        var complete: Int64 = 0
        var pending = [(URL, URL)]()
        for file in model.files {
            try Task.checkCancellation()
            guard let size = file.sizeBytes, size > 0, let expected = file.sha256, !expected.isEmpty,
                  file.url.scheme == "https", !file.relativePath.contains("/"),
                  !file.relativePath.isEmpty, !file.relativePath.hasPrefix(".") else { throw Failure.invalidContent }
            let target = folder.appendingPathComponent(file.relativePath)
            let partial = folder.appendingPathComponent(".\(file.relativePath).partial")
            let before = complete
            let notify: @Sendable (Int64) -> Void = { bytes in
                report(.init(bytesDownloaded: before + bytes, bytesTotal: total))
            }

            if try length(of: target) != size || !matches(target, expected: expected) {
                var existing = try length(of: partial) ?? 0
                if try existing > size || (existing == size && !matches(partial, expected: expected)) {
                    try fm.removeItem(at: partial)
                    existing = 0
                }
                if existing < size {
                    var request = URLRequest(url: file.url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    if existing > 0 { request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }
                    let download = ModelFileDownload(file: partial, offset: existing, size: size, report: notify)
                    do {
                        try await download.run(request, configuration: configuration)
                    } catch Failure.invalidRange where existing > 0 {
                        // Some mirrors reject every Range request. Retry only
                        // once and never discard the user's installed files.
                        try Task.checkCancellation()
                        guard try length(of: partial) == existing else { throw Failure.unsafeLocation }
                        try fm.removeItem(at: partial)
                        request.setValue(nil, forHTTPHeaderField: "Range")
                        let fresh = ModelFileDownload(file: partial, offset: 0, size: size, report: notify)
                        try await fresh.run(request, configuration: configuration)
                    }
                }
                try Task.checkCancellation()
                guard try length(of: partial) == size, try matches(partial, expected: expected) else {
                    try? fm.removeItem(at: partial)
                    throw Failure.invalidContent
                }
                pending.append((partial, target))
            }
            complete += size
            notify(size)
        }

        // Publish only after *every* file in the set has been checked.
        try Task.checkCancellation()
        for (staged, target) in pending {
            guard rename(staged.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func length(of file: URL) throws -> Int64? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unsafeLocation
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.unsafeLocation }
        return info.st_size
    }

    static func matches(_ file: URL, expected: String) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }
}

/// All mutable state, including cancellation before the first response, is
/// serialized on the URLSession delegate queue. No per-byte tasks on MainActor.
private final class ModelFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Failure = SpeechModelTransfer.Failure
    private let file: URL
    private let offset: Int64
    private let size: Int64
    private let report: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var handle: FileHandle?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var count: Int64 = 0
    private var lastReport: Int64 = 0

    init(file: URL, offset: Int64, size: Int64, report: @escaping @Sendable (Int64) -> Void) {
        self.file = file
        self.offset = offset
        self.size = size
        self.report = report
    }

    func run(_ request: URLRequest, configuration: URLSessionConfiguration) async throws {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.addOperation { [self] in
                    guard !cancelled else { continuation.resume(throwing: CancellationError()); return }
                    self.continuation = continuation
                    task = session.dataTask(with: request)
                    task?.resume()
                }
            }
        } onCancel: {
            queue.addOperation { [self] in
                cancelled = true
                task?.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard !cancelled else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            switch http.statusCode {
            case 200:
                count = 0 // Server ignored Range. Replace the partial, never append a second copy.
            case 206:
                guard http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(size - 1)/\(size)" else {
                    throw Failure.invalidRange
                }
                count = offset
            case 416:
                throw Failure.invalidRange
            default:
                throw URLError(.badServerResponse)
            }
            guard http.expectedContentLength < 0 || http.expectedContentLength == size - count else {
                throw count == 0 ? Failure.invalidContent : Failure.invalidRange
            }
            let fd = open(file.path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw Failure.unsafeLocation }
            let sink = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            handle = sink
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size == offset else { throw Failure.unsafeLocation }
            if count == 0 { try sink.truncate(atOffset: 0) }
            try sink.seek(toOffset: UInt64(count))
            report(count)
            lastReport = count
            completionHandler(.allow)
        } catch {
            finish(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle, !cancelled else { return }
        do {
            guard data.count <= size - count else { throw Failure.invalidContent }
            try handle.write(contentsOf: data)
            count += Int64(data.count)
            if count - lastReport >= 2_097_152 {
                lastReport = count
                report(count)
            }
        } catch {
            finish(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if cancelled { finish(CancellationError()) }
        else if let error { finish(error) }
        else { finish(count == size ? nil : Failure.invalidContent) }
    }

    private func finish(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        task = nil
        var failure = error
        do { try handle?.close() } catch { failure = failure ?? error }
        handle = nil
        if let failure { continuation.resume(throwing: failure) }
        else { continuation.resume() }
    }
}
