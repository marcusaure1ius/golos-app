import Foundation
import Darwin

/// The child opens the read end of a named pipe. If it stops reading, a
/// blocking FileHandle.write would prevent this actor from ever closing.
actor AudioWriter {
    enum Failure: Error, Equatable, Sendable { case closed, stalled, overflow, writeFailed }

    private let handle: FileHandle
    private let limit: Int
    private let stallTimeout: Duration
    private let onFailure: @Sendable (Failure) -> Void
    private var pending = [Data]()
    private var pendingBytes = 0
    private var closed = false
    private var failure: Failure?
    private var worker: Task<Void, Never>?

    /// Takes ownership of fd, including on setup failure.
    init(fd: Int32, limit: Int = 16_000 * 2 * 45, stallTimeout: Duration = .seconds(3),
         onFailure: @escaping @Sendable (Failure) -> Void = { _ in }) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
            Darwin.close(fd)
            throw Failure.writeFailed
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.limit = limit
        self.stallTimeout = stallTimeout
        self.onFailure = onFailure
    }

    func enqueue(_ bytes: Data) {
        guard !closed, failure == nil, !bytes.isEmpty else { return }
        guard bytes.count <= limit - pendingBytes else { return fail(.overflow) }
        pendingBytes += bytes.count
        pending.append(bytes)
        if worker == nil { worker = Task { await self.drain() } }
    }

    func flush() async throws {
        // An empty queue can still have a partially written chunk in flight.
        let active = worker
        await active?.value
        if let failure { throw failure }
        guard !closed else { throw Failure.closed }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        worker?.cancel()
        await worker?.value
        pending.removeAll()
        pendingBytes = 0
        try? handle.close()
    }

    private func fail(_ issue: Failure) {
        guard failure == nil, !closed else { return }
        failure = issue
        pending.removeAll()
        pendingBytes = 0
        onFailure(issue)
    }

    private func drain() async {
        defer { worker = nil }
        let fd = handle.fileDescriptor
        while !pending.isEmpty && !closed && failure == nil {
            let bytes = pending.removeFirst()
            var offset = 0
            var deadline = ContinuousClock.now.advanced(by: stallTimeout)
            while offset < bytes.count {
                guard !closed, !Task.isCancelled, failure == nil else { return }
                let sent = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                }
                if sent > 0 {
                    offset += sent
                    pendingBytes -= sent
                    deadline = ContinuousClock.now.advanced(by: stallTimeout)
                    continue
                }
                guard sent < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR else {
                    return fail(.writeFailed)
                }
                guard ContinuousClock.now < deadline else { return fail(.stalled) }
                // Suspend without blocking the main actor or preventing close().
                do { try await Task.sleep(for: .milliseconds(4)) } catch { return }
            }
        }
    }
}
