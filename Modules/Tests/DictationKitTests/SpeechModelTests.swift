import Foundation
import Testing
@testable import DictationKit

struct SpeechModelTests {
    @MainActor @Test func anUnconfiguredHostNeverUsesTheNormalProfile() {
        let status = SpeechModelInstaller()
        #expect(!status.installed)
    }

    @Test func aSingleCompleteInstallationIsUsedWithoutCopyingOrMixing() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let current = root.appendingPathComponent("current")
        let previous = root.appendingPathComponent("previous")
        let installation = GigaAMInstallation(primary: current, previous: previous)
        let small = ModelDescriptor(id: "fixture", displayName: "Test", files: [
            ModelFile(url: root, relativePath: "model.onnx", sha256: nil, sizeBytes: 3),
            ModelFile(url: root, relativePath: "vocab.txt", sha256: nil, sizeBytes: 1)
        ])
        #expect(installation.directory(for: small) == current)
        #expect(!fm.fileExists(atPath: root.path))
        try fm.createDirectory(at: current, withIntermediateDirectories: true)
        try fm.createDirectory(at: previous, withIntermediateDirectories: true)
        try Data([1]).write(to: current.appendingPathComponent("vocab.txt"))
        try Data([5, 6, 7]).write(to: previous.appendingPathComponent("model.onnx"))
        #expect(!small.isComplete(in: installation.directory(for: small)))
        try Data([1]).write(to: previous.appendingPathComponent("vocab.txt"))
        #expect(installation.directory(for: small) == previous)
        #expect(!fm.fileExists(atPath: current.appendingPathComponent("model.onnx").path))
        try Data([5, 6]).write(to: current.appendingPathComponent("model.onnx"))
        #expect(installation.directory(for: small) == previous)
        try Data([5, 6, 7]).write(to: current.appendingPathComponent("model.onnx"))
        #expect(installation.directory(for: small) == current)
        try fm.removeItem(at: current.appendingPathComponent("vocab.txt"))
        try fm.createDirectory(at: current.appendingPathComponent("vocab.txt"), withIntermediateDirectories: true)
        #expect(installation.directory(for: small) == previous)
    }
}
