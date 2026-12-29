import AppKit
import Foundation
import Testing
@testable import golos_meet

@MainActor
@Suite struct TestHostIsolationTests {
    @Test func acceptanceCopyRequiresItsOwnValidatedIdentifier() throws {
        let id = String(repeating: "abc1", count: 8)
        var info = ["CFBundleIdentifier": "local.golos.acceptance." + id, "GolosAcceptanceRun": id]
        #expect(AppRuntime.acceptanceRun(info: info) == id)
        let test = try AppProfile.resolve(info: info, isTestHost: true, testIdentifier: "acceptance-" + id)
        #expect(test.preferencesDomain != AppProfile.normal.preferencesDomain)
        #expect(test.keychainService != AppProfile.normal.keychainService)
        #expect(test.storageComponent != AppProfile.normal.storageComponent)
        #expect(throws: AppProfile.Failure.self) { try AppProfile.resolve(info: info, isTestHost: false, testIdentifier: "") }
        info["CFBundleIdentifier"] = AppProfile.normalBundleID
        #expect(AppRuntime.acceptanceRun(info: info) == nil)
        #expect(throws: AppProfile.Failure.self) { try AppProfile.resolve(info: info, isTestHost: false, testIdentifier: "") }
        for invalid in ["../workspace", "", String(repeating: "a", count: 31), String(repeating: "Z", count: 32)] {
            #expect(AppRuntime.acceptanceRun(info: ["GolosAcceptanceRun": invalid,
                                                     "CFBundleIdentifier": "local.golos.acceptance." + invalid]) == nil)
        }
    }

    @Test func detectsTestHostBeforeApplicationInitialization() {
        #expect(!AppRuntime.isTestHost(environment: [:]))
        #expect(AppRuntime.isTestHost(environment: ["GOLOS_MEET_TEST_MODE": "1"]))
        #expect(AppRuntime.isTestHost(environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))
        #expect(AppRuntime.isTestHost)
        #expect(AppLibraryState().library == nil)
        #expect(ProductionIndexing.shared == nil)
        #expect(ProductionAssignments.shared == nil)
        #expect(ProductionMemoryQueue.shared == nil)
        #expect(ProductionMemoryPanel.makeModel() == nil)
        #expect(ProductionKnowledgeSearch.service == nil)
        #expect(ProductionKnowledgeQuestions.makeModel() == nil)
    }

    @Test func uiTestShellRequiresTestModeAndKeepsIdentifierContract() {
        // Shell никогда не активируется вне изоляции test host (#105).
        #expect(!AppRuntime.uiTestShell(environment: ["GOLOS_MEET_UI_E2E": "1"]))
        #expect(!AppRuntime.uiTestShell(environment: ["GOLOS_MEET_TEST_MODE": "1"]))
        #expect(AppRuntime.uiTestShell(environment: ["GOLOS_MEET_TEST_MODE": "1", "GOLOS_MEET_UI_E2E": "1"]))
        // Стабильный идентификатор сценария: charset как у тестового профиля.
        #expect(AppRuntime.uiTestIdentifier(environment: ["GOLOS_MEET_UI_E2E_ID": "e09-theme"]) == "uitest-e09-theme")
        #expect(AppRuntime.uiTestIdentifier(environment: ["GOLOS_MEET_UI_E2E_ID": "../production"]) == nil)
        #expect(AppRuntime.uiTestIdentifier(environment: ["GOLOS_MEET_UI_E2E_ID": "пробел"]) == nil)
        #expect(AppRuntime.uiTestIdentifier(environment: ["GOLOS_MEET_UI_E2E_ID": String(repeating: "a", count: 33)]) == nil)
        #expect(AppRuntime.uiTestIdentifier(environment: [:]) == nil)
    }

    @Test func failedFixtureIsNotTreatedAsReadyOrAsALaunchTimeout() {
        enum Failure: Error { case synthetic }
        let clock = ContinuousClock()
        let start = clock.now
        #expect(!UITestSupport.runSeed { throw Failure.synthetic })
        #expect(start.duration(to: clock.now) < .seconds(5))
        #expect(UITestSupport.runSeed { try Task.checkCancellation() })
    }

    @Test func defaultPathsAndLibraryUseTemporaryStorage() throws {
        let root = AppPaths.appSupport.resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        #expect(root.path.hasPrefix(temporary.path + "/"))
        #expect(AppPaths.meetingsRoot.deletingLastPathComponent() == AppPaths.appSupport)
        #expect(AppPaths.modelsRoot.deletingLastPathComponent() == AppPaths.appSupport)
        #expect(Keychain.service.hasPrefix("golos-meet.tests."))
        #expect(AppRuntime.requireProfile() == .testing(AppRuntime.testStorage.lastPathComponent))
        #expect(AppRuntime.requireProfile().preferencesDomain.hasPrefix("com.golos.golos-meet.tests."))

        let id = "isolation-\(UUID())"
        let folder = AppPaths.meetingDir(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("synthetic audio".utf8).write(to: folder.appendingPathComponent("mic.wav"))
        let library = MeetingLibrary()
        library.reload()
        #expect(library.summaries.contains { $0.id == id })
    }

    @Test func closingTheLastProjectWindowDoesNotQuitDictationOrTheMenuBar() {
        let delegate = AppDelegate()
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
    }

    @Test func testLaunchDoesNotRescueRecordOrEnqueue() throws {
        // A damaged synthetic recording would be repaired/enqueued by production startup.
        let folder = AppPaths.meetingDir("unfinished-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("mic.wav")
        let original = Data("unfinished synthetic WAV".utf8)
        try original.write(to: audio)
        let delegate = AppDelegate()
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        #expect(delegate.coordinator == nil)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        #expect(try Data(contentsOf: audio) == original)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("meta.json").path))
        #expect(MeetingProcessor.shared.busyMeetingsCount == 0)
    }
}
