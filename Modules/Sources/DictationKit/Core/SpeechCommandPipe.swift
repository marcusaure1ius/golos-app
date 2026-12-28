import Foundation
import Darwin

/// Bounded JSON-lines output to the recogniser. stdin is a separate pipe from
/// PCM and can fill up too (for example, a large recognition dictionary).
public actor SpeechCommandPipe {
    public enum Failure: Error, Equatable, Sendable { case closed, timeout, interrupted }
    private let handle: FileHandle
    private var writing = false
    private var closed = false

    public init(_ handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags != -1, fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else { throw Failure.closed }
        self.handle = handle
    }

    /// Callers correlate responses by id, and serialize control messages. If
    /// interrupted mid-line, never append another command to a partial JSON.
    public func send<T: Encodable & Sendable>(_ command: T, until deadline: ContinuousClock.Instant) async throws {
        guard !closed else { throw Failure.closed }
        guard !writing else { throw Failure.interrupted }
        writing = true
        defer { writing = false }
        do {
            try Task.checkCancellation()
            var bytes = try JSONEncoder().encode(command)
            bytes.append(0x0A)
            let fd = handle.fileDescriptor
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                guard !closed else { throw Failure.closed }
                guard ContinuousClock.now < deadline else { throw Failure.timeout }
                let count = bytes.withUnsafeBytes { raw -> Int in
                    guard let address = raw.baseAddress else { return 0 }
                    return Darwin.write(fd, address.advanced(by: offset), raw.count - offset)
                }
                if count > 0 {
                    offset += count
                } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    try await Task.sleep(for: .milliseconds(4))
                } else {
                    throw Failure.closed
                }
            }
        } catch {
            close()
            throw error
        }
    }

    /// Both helpers exit on stdin EOF. An explicit shutdown request can itself
    /// get stuck behind an unread command when the child is unresponsive.
    public func close() {
        guard !closed else { return }
        closed = true
        try? handle.close()
    }
}
