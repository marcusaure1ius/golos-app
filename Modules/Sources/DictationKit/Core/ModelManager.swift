import Foundation

/// Состояние одной загрузки.
struct ModelDownloadProgress: Equatable, Sendable {
    let bytesDownloaded: Int64
    let bytesTotal: Int64
    var fraction: Double {
        guard bytesTotal > 0 else { return 0 }
        return Double(bytesDownloaded) / Double(bytesTotal)
    }
}

/// Описание одной модели (несколько файлов в одном bundle).
struct ModelDescriptor: Sendable {
    let id: String              // "e2e_ctc"
    let displayName: String     // "Качество" / "Скорость"
    let files: [ModelFile]      // model.onnx, vocab.txt, ...
}

struct ModelFile: Sendable {
    let url: URL
    let relativePath: String
    let sha256: String?         // optional verification
    let sizeBytes: Int64?       // nil = неизвестно до загрузки
}

/// Both local recognisers accept the same CTC model. Select a *complete*
/// installation as a pair. Never combine a model and vocabulary from two roots.
public struct GigaAMInstallation: Sendable {
    public let primary: URL
    public let previous: URL?

    public init(primary: URL, previous: URL? = nil) {
        self.primary = primary
        self.previous = previous
    }

    public var directory: URL { directory(for: .gigaam) }
    public var isInstalled: Bool { ModelDescriptor.gigaam.isComplete(in: directory) }

    public func verifiedDirectory() async -> URL? { await verifiedDirectory(for: .gigaam) }

    func verifiedDirectory(for model: ModelDescriptor) async -> URL? {
        for dir in [primary, previous].compactMap({ $0 }) {
            if await SpeechModelIntegrity.shared.verify(model, in: dir) { return dir }
            if Task.isCancelled { break }
        }
        return nil
    }

    func directory(for model: ModelDescriptor) -> URL {
        if model.isComplete(in: primary) { return primary }
        if let previous, model.isComplete(in: previous) { return previous }
        return primary
    }
}

extension ModelDescriptor {
    func isComplete(in dir: URL) -> Bool {
        guard !files.isEmpty else { return false }
        return files.allSatisfy { item in
            let file = dir.appendingPathComponent(item.relativePath)
            return SpeechModelIntegrity.candidate(file, item)
        }
    }
}

@MainActor
public final class SpeechModelInstaller: ObservableObject {
    var installation: GigaAMInstallation?
    public var installed: Bool { isInstalled(.gigaam) }
    public var fraction: Double? { progress.map { min(1, max(0, $0.fraction)) } }
    public var failure: String? { error }
    @Published public private(set) var checking = false
    public var repairNeeded: Bool {
        guard let installation, !installed else { return false }
        return [installation.primary, installation.previous].compactMap { $0 }.contains { root in
            ModelDescriptor.gigaam.files.contains { file in
                FileManager.default.fileExists(atPath: root.appendingPathComponent(file.relativePath).path)
            }
        }
    }

    public func refreshAvailability() { objectWillChange.send() }

    public func checkInstallation() async {
        guard !checking, transfer == nil, let installation else { return }
        checking = true
        defer { checking = false }
        _ = await installation.verifiedDirectory()
    }

    @Published private(set) var progress: ModelDownloadProgress?
    @Published private(set) var error: String?
    private var transfer: Task<Void, Error>?
    private var activeID: UUID?

    func isInstalled(_ desc: ModelDescriptor) -> Bool {
        guard let installation else { return false }
        return desc.isComplete(in: installation.directory(for: desc))
    }

    public func install() async {
        guard let installation, transfer == nil, !checking, !DictationFeature.shared.isIsolated else { return }
        if installed {
            await checkInstallation()
            guard !installed, transfer == nil, !Task.isCancelled else { return }
        }
        let descriptor = ModelDescriptor.gigaam
        let runID = UUID()
        activeID = runID
        error = nil
        progress = .init(bytesDownloaded: 0, bytesTotal: descriptor.files.compactMap(\.sizeBytes).reduce(0, +))
        let task = Task { [weak self] in
            try await SpeechModelTransfer.install(descriptor, in: installation.primary) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.activeID == runID else { return }
                    self.progress = progress
                }
            }
        }
        transfer = task
        defer { progress = nil; activeID = nil; transfer = nil }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard await installation.verifiedDirectory() != nil else { throw SpeechModelTransfer.Failure.invalidContent }
            await DictationFeature.shared.warmInstalledModel()
        } catch is CancellationError {
            // A later user-initiated retry can resume the staging file.
        } catch let error as URLError where error.code == .cancelled {
        } catch is SpeechModelTransfer.Failure {
            self.error = "Не удалось проверить файлы GigaAM. Повтори загрузку."
        } catch {
            self.error = "Не удалось установить GigaAM. Проверь подключение и свободное место."
        }
    }

    public func cancel() {
        transfer?.cancel()
    }
}

// MARK: Модель GigaAM-v3 (единственная)

extension ModelDescriptor {
    /// Единственная модель — GigaAM-v3 e2e CTC (ONNX), со встроенной пунктуацией/нормализацией.
    /// Источник: https://huggingface.co/istupakov/gigaam-v3-onnx (MIT, ONNX-конверсия GigaAM-v3
    /// от SaluteDevices). sha256/размеры сверены с HF tree API. Файлы сохраняются как
    /// model.onnx + vocab.txt — именно их ждёт GigaAMModel::load в sidecar при FP32.
    static let gigaam = ModelDescriptor(
        id: "e2e_ctc",
        displayName: "GigaAM-v3",
        files: [
            ModelFile(
                url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/main/v3_e2e_ctc.onnx")!,
                relativePath: "model.onnx",
                sha256: "377701bd33568f4733feec2db5b2dc12544fd09a5a5dfa69ccf55d161f84027a",
                sizeBytes: 885_950_079
            ),
            ModelFile(
                url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/main/v3_e2e_ctc_vocab.txt")!,
                relativePath: "vocab.txt",
                sha256: "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd",
                sizeBytes: 2007
            ),
        ]
    )
}
