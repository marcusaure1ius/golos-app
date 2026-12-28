import Foundation
import Darwin

/// Runs off the UI thread. Never invoke a shell, expose stderr, inherit a token or accept a URL from a release.
enum LocalCommand {
    @discardableResult
    static func run(_ path: String, _ arguments: [String], limit: Int = 128 * 1024,
                    timeout: TimeInterval = 20, failure: String,
                    received: (Int) -> Void = { _ in }) throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = arguments
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1",
            "GH_NO_UPDATE_NOTIFIER": "1", "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1",
            "GH_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0"
        ]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let handle = pipe.fileHandleForReading
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw UpdateFailure(failure) }
        defer { try? handle.close() }
        do { try process.run() } catch { throw UpdateFailure(failure) }
        defer { if process.isRunning { process.terminate() } }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw UpdateFailure("Время ожидания истекло. Попробуйте ещё раз.")
            }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard count <= limit - data.count else { throw UpdateFailure(failure) }
                data.append(contentsOf: buffer.prefix(count))
                received(data.count)
            } else if count == 0 && !process.isRunning {
                break
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw UpdateFailure(failure)
            } else {
                Thread.sleep(forTimeInterval: 0.016)
            }
        }
        guard process.terminationStatus == 0 else { throw UpdateFailure(failure) }
        return data
    }
}

public enum GitHubUpdates {
    private static func api(_ resource: String, limit: Int, asset: Bool,
                            received: (Int) -> Void = { _ in }) throws -> Data {
        let paths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        guard let gh = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw UpdateFailure("Для доступа к приватным релизам установите GitHub CLI и войдите через gh auth login.")
        }
        let media = asset ? "application/octet-stream" : "application/vnd.github+json"
        let args = ["api", "--hostname", "github.com", "--method", "GET", "-H", "Accept: \(media)",
                    "repos/\(Release.repository)/releases\(resource)"]
        return try LocalCommand.run(gh, args, limit: limit, timeout: asset ? 120 : 20,
                                    failure: "Нет доступа к релизам golos-app. Проверьте интернет и вход в GitHub CLI.",
                                    received: received)
    }
    public static func check(current: ReleaseVersion, previews: Bool = false) throws -> Release? {
        let response = try api("?per_page=100", limit: 4 * 1024 * 1024, asset: false)
        return try Release.latest(in: response, than: current, previews: previews)
    }
    static func fetch(_ asset: Release.Asset, received: (Int) -> Void = { _ in }) throws -> Data {
        let data = try api("/assets/\(asset.id)", limit: asset.size, asset: true, received: received)
        try asset.verify(data)
        return data
    }
}
