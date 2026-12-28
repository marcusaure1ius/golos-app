import Foundation
import os

/// Do not read the entire ONNX file on MainActor. Both dictation and meetings
/// can request the same file at launch. The actor serializes their first check.
actor SpeechModelIntegrity {
    static let shared = SpeechModelIntegrity()
    private struct Signature: Sendable, Equatable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let modified: (Int, Int)
        let changed: (Int, Int)
        let digest: String?

        init?(file: URL, asset: ModelFile) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, asset.sizeBytes.map({ $0 == info.st_size }) ?? true,
                  FileManager.default.isReadableFile(atPath: file.path) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
            changed = (info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
            digest = asset.sha256
        }

        static func == (a: Self, b: Self) -> Bool {
            a.device == b.device && a.inode == b.inode && a.size == b.size &&
            a.modified == b.modified && a.changed == b.changed && a.digest == b.digest
        }
    }

    private struct Result: Sendable {
        let signature: Signature
        let matches: Bool
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [URL: Result]())

    /// Cheap snapshot for SwiftUI. A changed file is checked again on access.
    nonisolated static func candidate(_ file: URL, _ asset: ModelFile) -> Bool {
        guard let stamp = Signature(file: file, asset: asset) else { return false }
        guard let last = cache.withLock({ $0[file] }), last.signature == stamp else { return true }
        return last.matches
    }

    func verify(_ model: ModelDescriptor, in directory: URL) -> Bool {
        guard !model.files.isEmpty else { return false }
        var checked = [(URL, ModelFile, Signature)]()
        for asset in model.files {
            let file = directory.appendingPathComponent(asset.relativePath)
            guard !Task.isCancelled, let stamp = Signature(file: file, asset: asset) else { return false }
            if let last = Self.cache.withLock({ $0[file] }), last.signature == stamp {
                guard last.matches else { return false }
            } else if let digest = asset.sha256 {
                let valid: Bool
                do {
                    valid = try SpeechModelTransfer.matches(file, expected: digest)
                } catch is CancellationError {
                    return false
                } catch {
                    return false
                }
                guard stamp == Signature(file: file, asset: asset) else { return false }
                Self.cache.withLock { $0[file] = Result(signature: stamp, matches: valid) }
                if !valid { return false }
            }
            checked.append((file, asset, stamp))
        }
        return !Task.isCancelled && checked.allSatisfy { file, asset, stamp in
            stamp == Signature(file: file, asset: asset)
        }
    }
}
