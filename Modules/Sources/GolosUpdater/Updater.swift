import AppKit
import AppUpdates

/// The helper runs out of the installed bundle. It has no network access logic or credentials.
@main enum Updater {
    @MainActor static func main() async {
        let args = CommandLine.arguments
        guard args.count == 4 || (args.count == 5 && args.last == "--verify-relaunch"),
              let parent = Int32(args[1]), parent > 1,
              let version = ReleaseVersion(args[2]), let nonce = UUID(uuidString: args[3]) else { exit(2) }
        let test = args.count == 5
        let executable = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
        let target = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard let job = try? Installation(target: target, version: version, nonce: nonce),
              executable.path == job.helper.path else { exit(3) }
        let root = test ? job.target.deletingLastPathComponent() : nil
        guard let reservation = try? LaunchGuard.reserveUpdate(in: root) else { exit(8) }
        defer { withExtendedLifetime(reservation) {} }

        for _ in 0..<450 {
            if kill(parent, 0) < 0 && errno == ESRCH { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard kill(parent, 0) < 0 && errno == ESRCH else { exit(4) }

        func start(_ arguments: [String]) async throws -> NSRunningApplication {
            let config = NSWorkspace.OpenConfiguration()
            if test { config.environment = ["GOLOS_MEET_TEST_MODE": "1"] }
            config.activates = !test
            config.addsToRecentItems = false
            // Test copies share a bundle id with the user's app. Never redirect a test into it.
            config.createsNewApplicationInstance = test
            config.arguments = arguments + (test ? ["--smoke", "--verify-relaunch"] : [])
            return try await NSWorkspace.shared.openApplication(at: job.target, configuration: config)
        }
        var swapped = false
        var checked = false
        do {
            try job.validate()
            checked = true
            // A Dock launch could have won the race before the helper reserved the handoff.
            // In that case leave the running instance and its bundle untouched.
            guard (try? LaunchGuard.enter(relaunch: true, in: root)) != nil else {
                try? FileManager.default.removeItem(at: job.staging)
                return
            }
            try job.swap()
            swapped = true
            let launched = try await start(["--confirm-update", nonce.uuidString])
            for _ in 0..<300 {
                if job.confirmed || launched.isTerminated { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            if !job.confirmed {
                // Never interrupt a running app after the timeout. Keep the previous build in staging.
                guard launched.isTerminated else { exit(5) }
                throw UpdateFailure("Обновление не запустилось.")
            }
            try? FileManager.default.removeItem(at: job.staging)
        } catch {
            if swapped {
                do { try job.swap() }
                catch { exit(6) } // Preserve both versions if the volume stops accepting writes.
            }
            if checked { try? FileManager.default.removeItem(at: job.staging) }
            _ = try? await start(["--update-rolled-back"])
            exit(7)
        }
    }
}
