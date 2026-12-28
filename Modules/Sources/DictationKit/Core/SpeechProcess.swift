import Foundation
import Darwin

/// Wait only for a subprocess launched by the recogniser. A cancelled task
/// group cannot interrupt Process.waitUntilExit() on a hung child.
public enum SpeechProcess {
    public static func finish(_ child: Process) async {
        guard child.isRunning else { return }
        await Task.detached(priority: .utility) {
            func wait(_ grace: Duration) async {
                let end = ContinuousClock.now.advanced(by: grace)
                while child.isRunning && ContinuousClock.now < end {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
            await wait(.milliseconds(550))
            guard child.isRunning else { return }
            child.terminate()
            await wait(.milliseconds(350))
            let pid = child.processIdentifier
            if pid > 1 && child.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
                await wait(.milliseconds(250))
            }
        }.value
    }
}
