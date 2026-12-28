import Foundation
import Darwin

/// Advisory locks survive a bundle exchange, but are automatically released on exit.
/// Keep the files in place so two callers never lock different inodes for the same role.
public final class LaunchGuard {
    private let descriptor: Int32
    private init(_ directory: URL, _ role: String) throws {
        let path = directory.appendingPathComponent(Release.identifier + "." + role + ".lock")
        let fd = open(path.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw UpdateFailure("Не удалось получить доступ к запуску «Голоса».")
        }
        descriptor = fd
    }
    deinit { close(descriptor) }

    private static var directory: URL { FileManager.default.temporaryDirectory }

    static func reserveUpdate(in root: URL? = nil) throws -> LaunchGuard {
        try LaunchGuard(root ?? directory, "updating")
    }

    /// Reserve before spawning. Process duplicates the locked descriptor onto the helper's
    /// otherwise unused stdin. The lock is continuous even if the parent exits immediately.
    public static func startUpdater(_ worker: Process, in root: URL? = nil) throws {
        let reservation = try reserveUpdate(in: root)
        try withExtendedLifetime(reservation) {
            worker.standardInput = FileHandle(fileDescriptor: reservation.descriptor, closeOnDealloc: false)
            try worker.run()
        }
    }

    /// Called before creating the workspace, recording coordinator or menu bar item.
    public static func enter(relaunch: Bool, in root: URL? = nil) throws -> LaunchGuard {
        let gate = relaunch ? nil : try reserveUpdate(in: root)
        defer { withExtendedLifetime(gate) {} }
        return try LaunchGuard(root ?? directory, "running")
    }
}
