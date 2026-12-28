import Foundation
import Darwin

/// A slow stream may take longer than the idle limit. Progress never extends the hard cap.
struct TransferDeadline {
    private let end: TimeInterval
    private let idle: TimeInterval?
    private var lastByte: TimeInterval

    init(start: TimeInterval, timeout: TimeInterval, idle: TimeInterval?) {
        end = start + timeout
        self.idle = idle
        lastByte = start
    }

    mutating func advanced(at now: TimeInterval) { lastByte = now }

    func check(at now: TimeInterval) throws {
        guard now < end else { throw UpdateFailure("Время ожидания истекло. Попробуйте ещё раз.") }
        if let idle, now - lastByte >= idle {
            throw UpdateFailure("Загрузка остановилась. Проверьте соединение и повторите попытку.")
        }
    }
}

/// Runs off the UI thread. Never invoke a shell, expose stderr, inherit a token or accept a URL from a release.
enum LocalCommand {
    struct InterruptedTransfer: Error {}

    @discardableResult
    static func run(_ path: String, _ arguments: [String], limit: Int = 128 * 1024,
                    timeout: TimeInterval = 20, idleTimeout: TimeInterval? = nil,
                    retryPrefix: [UInt8]? = nil, failure: String,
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
        var deadline = TransferDeadline(start: ProcessInfo.processInfo.systemUptime, timeout: timeout, idle: idleTimeout)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            try Task.checkCancellation()
            let now = ProcessInfo.processInfo.systemUptime
            try deadline.check(at: now)
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard count <= limit - data.count else { throw UpdateFailure(failure) }
                data.append(contentsOf: buffer.prefix(count))
                deadline.advanced(at: now)
                received(data.count)
            } else if count == 0 && !process.isRunning {
                break
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw UpdateFailure(failure)
            } else {
                Thread.sleep(forTimeInterval: 0.016)
            }
        }
        guard process.terminationStatus == 0 else {
            if let retryPrefix, data.count < limit, data.starts(with: retryPrefix) { throw InterruptedTransfer() }
            throw UpdateFailure(failure)
        }
        return data
    }
}

public enum GitHubUpdates {
    // gh can write a JSON error body to stdout. Retry only a partial ZIP from our packager.
    static let zipHeader: [UInt8] = [0x50, 0x4b, 0x03, 0x04]

    private static func api(_ asset: Release.Asset? = nil,
                            received: (Int) -> Void = { _ in }) throws -> Data {
        let paths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
        guard let gh = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw UpdateFailure("Для доступа к приватным релизам установите GitHub CLI и войдите через gh auth login.")
        }
        let media = asset != nil ? "application/octet-stream" : "application/vnd.github+json"
        let resource = asset.map { "/assets/\($0.id)" } ?? "?per_page=100"
        let args = ["api", "--hostname", "github.com", "--method", "GET", "-H", "Accept: \(media)",
                    "repos/\(Release.repository)/releases\(resource)"]
        guard let asset else {
            return try LocalCommand.run(gh, args, limit: 4 * 1024 * 1024,
                                        failure: "Не удалось проверить обновления. Проверьте интернет и вход в GitHub CLI.")
        }
        let archive = asset.name == Release.archive
        return try LocalCommand.run(gh, args, limit: asset.size, timeout: archive ? 1800 : 120,
                                    idleTimeout: archive ? 120 : nil,
                                    retryPrefix: archive ? zipHeader : nil,
                                    failure: archive ? "Не удалось загрузить архив обновления. Повторите попытку."
                                                     : "Не удалось загрузить подпись обновления. Повторите попытку.",
                                    received: received)
    }
    public static func check(current: ReleaseVersion, previews: Bool = false) throws -> Release? {
        let response = try api()
        return try Release.latest(in: response, than: current, previews: previews)
    }
    static func fetch(_ asset: Release.Asset, received: (Int) -> Void = { _ in }) throws -> Data {
        try download(asset, received: received) {
            try api(asset, received: received)
        }
    }

    static func download(_ asset: Release.Asset, received: (Int) -> Void, read: () throws -> Data) throws -> Data {
        for attempt in 0...1 {
            try Task.checkCancellation()
            do {
                let data = try read()
                if asset.name == Release.archive, data.count < asset.size, data.starts(with: zipHeader) {
                    throw LocalCommand.InterruptedTransfer()
                }
                try asset.verify(data)
                return data
            } catch is LocalCommand.InterruptedTransfer {
                if attempt == 1 { break }
                try Task.checkCancellation()
                received(0)
            }
        }
        throw UpdateFailure("Соединение прервалось при загрузке обновления. Повторите попытку.")
    }
}
