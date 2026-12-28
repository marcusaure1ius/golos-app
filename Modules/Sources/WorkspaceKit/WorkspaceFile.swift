import Darwin
import Foundation

/// The active chat and task history is an internal application file. This
/// restriction is based on identity, not a reserved name or extension.
public enum WorkspaceStorage {
  public static var defaultFile: URL {
    URL.applicationSupportDirectory.appending(path: "Golos Workspace/Workspace.json")
  }

  /// Migration keeps the original snapshots. Treat them like current history,
  /// but only beside a real workspace layout, not every file called Workspace.json.
  static func previousFiles(nextTo storage: URL) -> [URL] {
    let folder = storage.deletingLastPathComponent()
    guard storage.lastPathComponent == "Workspace.json", folder.lastPathComponent == "Golos Workspace"
    else { return [] }
    return ["Golos Meet Focus 07", "Golos Meet Focus"].map {
      folder.deletingLastPathComponent().appending(path: $0 + "/Workspace.json")
    }
  }

  public static func isHistory(_ input: URL, at storage: URL?, opened: FileHandle? = nil) -> Bool {
    guard let storage, input.isFileURL else { return false }
    let candidate = input.resolvingSymlinksInPath().standardizedFileURL
    let stamp: WorkspaceFile.Revision?
    if let opened {
      var info = stat()
      guard fstat(opened.fileDescriptor, &info) == 0 else { return true }
      stamp = WorkspaceFile.Revision(info)
    } else {
      stamp = try? WorkspaceFile.revision(at: candidate)
    }
    for file in [storage] + previousFiles(nextTo: storage) {
      let canonical = file.resolvingSymlinksInPath().standardizedFileURL
      if candidate.path == canonical.path { return true }
      guard let stamp, let protected = try? WorkspaceFile.revision(at: canonical) else { continue }
      if stamp.device == protected.device && stamp.inode == protected.inode { return true }
    }
    return false
  }

  /// Give PDFKit, Vision and text readers bytes from the descriptor we checked.
  /// Reopening a path validated during enumeration can read a different file.
  public static func documentData(at url: URL, excluding storage: URL?, maximumBytes: Int) throws -> Data {
    try WorkspaceFile.read(at: url, maximumBytes: maximumBytes, excluding: storage).0
  }
}

/// Protects chat/task snapshots written by different windows or app builds.
/// A stale window can export a private copy but cannot replace newer history.
struct WorkspaceFile {
  struct Revision: Equatable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let bytes: off_t
    let modified: time_t
    let nanoseconds: Int
    let changed: time_t
    let changeNanos: Int

    init(_ s: stat) {
      device = s.st_dev
      inode = s.st_ino
      bytes = s.st_size
      modified = s.st_mtimespec.tv_sec
      nanoseconds = s.st_mtimespec.tv_nsec
      changed = s.st_ctimespec.tv_sec
      changeNanos = s.st_ctimespec.tv_nsec
    }
  }
  enum Conflict: Error { case changed }

  static func revision(at url: URL) throws -> Revision? {
    guard url.isFileURL else { throw CocoaError(.fileReadInvalidFileName) }
    var s = stat()
    guard lstat(url.path, &s) == 0 else {
      if errno == ENOENT { return nil }
      throw CocoaError(.fileReadUnknown)
    }
    guard s.st_mode & S_IFMT == S_IFREG else { throw Conflict.changed }
    return Revision(s)
  }

  static func read(at url: URL, maximumBytes: Int? = nil, excluding storage: URL? = nil) throws -> (Data, Revision) {
    guard let version = try revision(at: url) else { throw CocoaError(.fileReadNoSuchFile) }
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var opened = stat()
    guard fstat(fd, &opened) == 0, Revision(opened) == version else { throw Conflict.changed }
    guard !WorkspaceStorage.isHistory(url, at: storage, opened: handle) else { throw CocoaError(.fileReadNoPermission) }
    let data: Data
    if let maximumBytes {
      guard version.bytes <= maximumBytes, let count = Int(exactly: version.bytes) else {
        throw CocoaError(.fileReadTooLarge)
      }
      try Task.checkCancellation()
      data = count == 0 ? Data() : try handle.read(upToCount: count) ?? Data()
      try Task.checkCancellation()
    } else {
      data = try handle.readToEnd() ?? Data()
    }
    guard try revision(at: url) == version, data.count == version.bytes,
          !WorkspaceStorage.isHistory(url, at: storage, opened: handle) else { throw Conflict.changed }
    return (data, version)
  }

  static func check(_ url: URL, expected: Revision?) throws {
    guard try revision(at: url) == expected else { throw Conflict.changed }
  }

  /// Covers both publication and the wait between writing a deletion marker
  /// and committing the same change in the project catalogue.
  final class Lease {
    fileprivate let url: URL
    private let descriptor: Int32
    init(_ url: URL) throws {
      let directory = url.deletingLastPathComponent()
      guard url.isFileURL else { throw CocoaError(.fileWriteInvalidFileName) }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
      let lockURL = directory.appendingPathComponent(".\(url.lastPathComponent).lock")
      let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
      guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
      var s = stat()
      guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
            flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        throw Conflict.changed
      }
      self.url = url
      descriptor = fd
    }
    deinit { close(descriptor) }
  }

  static func commit(_ data: Data, to url: URL, replacing expected: Revision?, lease: Lease?) throws -> Revision {
    // Even the very first publication must hold the stable lock. Otherwise
    // another instance may publish its revision before our final stat.
    let lease = try lease ?? Lease(url)
    guard lease.url == url else { throw Conflict.changed }
    return try withExtendedLifetime(lease) {
      try publish(data, to: url, replacing: expected)
    }
  }

  static func export(_ data: Data, to url: URL) throws {
    // The recovery panel only creates a NEW name in an existing folder.
    // Never leave a lock file in the user's export directory.
    _ = try publish(data, to: url, replacing: nil)
  }

  private static func publish(_ data: Data, to url: URL, replacing expected: Revision?) throws -> Revision {
    let directory = url.deletingLastPathComponent()
    try check(url, expected: expected)

    let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
    let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { _ = unlink(temp.path) }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? output.close() }
    try output.write(contentsOf: data)
    var written = stat()
    guard fstat(fd, &written) == 0, written.st_size == data.count else { throw CocoaError(.fileWriteUnknown) }
    // A previous version of the app may not yet participate in the lock.
    try check(url, expected: expected)
    if expected == nil {
      guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
        if errno == EEXIST { throw Conflict.changed }
        throw CocoaError(.fileWriteUnknown)
      }
    } else if rename(temp.path, url.path) != 0 {
      throw CocoaError(.fileWriteUnknown)
    }
    // Reject even a non-participating writer's replacement. The descriptor
    // still pins our inode, so it cannot be reused while checking the name.
    guard let version = try revision(at: url), version.device == written.st_dev, version.inode == written.st_ino,
          version.bytes == written.st_size, version.modified == written.st_mtimespec.tv_sec,
          version.nanoseconds == written.st_mtimespec.tv_nsec else { throw Conflict.changed }
    return version
  }
}
