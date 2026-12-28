import Foundation
import DictationKit

/// Keep both clients on the same CTC installation. A QA build must never
/// discover files in the normal app's Application Support directory.
enum SpeechModels {
    static var gigaAM: GigaAMInstallation {
        let primary = AppPaths.modelDir("gigaam-v3")
        guard !AppRuntime.isTestHost, case .success(.normal) = AppRuntime.profileResolution else {
            return .init(primary: primary)
        }
        let previous = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("golos/models/e2e_ctc", isDirectory: true)
        return .init(primary: primary, previous: previous)
    }

    static var available: [ASRModelChoice] {
        var ready = [ASRModelChoice]()
        if gigaAM.isInstalled { ready.append(.speed) }
        if matchesWhisper(whisper) { ready.append(.quality) }
        return ready
    }

    /// A missing preferred model must not cause a local recording to fail.
    /// Do not overwrite the preference when a removable disk is unplugged.
    static func active(_ preferred: ASRModelChoice, in ready: [ASRModelChoice]) -> ASRModelChoice? {
        ready.contains(preferred) ? preferred : ready.first
    }

    struct Verified {
        let choice: ASRModelChoice
        let path: URL
    }

    static func verifiedPreferred(_ preference: ASRModelChoice, gigaAM: GigaAMInstallation? = nil,
                                  whisper: URL? = nil) async -> Verified? {
        let whisper = whisper ?? Self.whisper
        if preference == .quality, matchesWhisper(whisper) { return .init(choice: .quality, path: whisper) }
        if let directory = await (gigaAM ?? Self.gigaAM).verifiedDirectory() { return .init(choice: .speed, path: directory) }
        guard !Task.isCancelled, matchesWhisper(whisper) else { return nil }
        return .init(choice: .quality, path: whisper)
    }

    private static let customKey = "speech.whisperLargeV3Path"
    static var defaultWhisper: URL {
        AppPaths.modelDir("whisper-large-v3").appendingPathComponent("ggml-large-v3.bin")
    }
    static var whisper: URL {
        customWhisper(in: AppPreferences.current) ?? defaultWhisper
    }
    static func customWhisper(in defaults: UserDefaults) -> URL? {
        guard let path = defaults.string(forKey: customKey), path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Standard ggml-large-v3.bin (FP16). Size and GGML dimensions let us catch
    /// truncated or unrelated models before passing a file to whisper.cpp.
    static func matchesWhisper(_ file: URL) -> Bool {
        guard file.isFileURL, file.pathExtension.lowercased() == "bin",
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, info.fileSize == 3_095_033_483,
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let layout: [Int32] = [0x67676D6C, 51_866, 1_500, 1280, 20, 32, 448, 1280, 20, 32, 128, 1]
        let header = layout.map(\.littleEndian).withUnsafeBytes { Data($0) }
        return (try? handle.read(upToCount: header.count)) == header
    }

    @discardableResult
    static func selectWhisper(_ file: URL?, in defaults: UserDefaults) -> Bool {
        guard let file else {
            defaults.removeObject(forKey: customKey)
            return true
        }
        guard matchesWhisper(file) else { return false }
        defaults.set(file.path, forKey: customKey)
        return true
    }
}
