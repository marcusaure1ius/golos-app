import WorkspaceKit
import DictationKit
import SwiftUI
import AppKit
import Combine
import AppUpdates

@main
struct golos_meetApp: App {
    private static let instance: LaunchGuard? = {
        let args = CommandLine.arguments
        let smoke = AppRuntime.isTestHost && args.contains("--verify-relaunch")
        guard smoke || (try? AppRuntime.profileResolution.get()) == .normal else { return nil }
        let root = smoke ? Bundle.main.bundleURL.deletingLastPathComponent() : nil
        do {
            return try LaunchGuard.enter(relaunch: args.contains("--confirm-update") ||
                                         args.contains("--update-rolled-back"), in: root)
        } catch {
            if !smoke {
                NSRunningApplication.runningApplications(withBundleIdentifier: Release.identifier)
                    .first { $0.processIdentifier != getpid() && !$0.isTerminated }?.activate()
            }
            exit(0)
        }
    }()
    init() {
        if case .success = AppRuntime.profileResolution {
            DictationFeature.usePreferences(AppPreferences.current)
        }
    }
    private let launchGuard = Self.instance
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject private var state = AppLibraryState.shared
    @Environment(\.openWindow) private var openWindow
    var body: some Scene {
        Window("Голос", id: "workspace") {
            if UnifiedRuntime.enabled {
                // The workspace observes its project library. Resolve it only
                // after validating the profile, before any access to SQLite.
                UnifiedWorkspace(state: state, projects: ProjectLibrary.shared)
                    .defaultAppStorage(AppPreferences.current)
            } else if let library = state.library {
                ProductionRootView(library: library)
            } else if let error = state.configurationError {
                ContentUnavailableView("Не удалось открыть Голос", systemImage: "exclamationmark.triangle",
                                       description: Text(error))
            } else { EmptyView() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1460, height: 890)
        .commands {
            if UnifiedRuntime.enabled {
                WorkspaceCommands()
                CommandGroup(after: .appInfo) {
                    Button("Проверить обновления…") { AppUpdateController.shared.check() }
                }
                CommandMenu("Диктовка") {
                    Button("Проекты и чаты") { openWindow(id:"workspace") }
                    Divider()
                    Button("Диктовка…") { WorkspaceAction.preferences(.voice) }
                    Button("Словарь…") { WorkspaceAction.preferences(.dictionary) }
                    Button("Микрофон…") { WorkspaceAction.preferences(.microphone) }
                }
            }
        }
    }
}

struct UnifiedWorkspace: View {
    @State private var memoryDrafts = MemoryEditDrafts()
    @ObservedObject var state: AppLibraryState
    @ObservedObject var projects: ProjectLibrary
    @ObservedObject private var documents = DocumentLibrary.shared

    var body: some View {
        WorkspaceView(location: AppRuntime.isTestHost
                        ? AppRuntime.testStorage.appendingPathComponent("Workspace.json")
                        : WorkspaceStorage.defaultFile,
                      projects: projects.workspaceProjects,
                      knowledge: DocumentLibrary.chatKnowledge, documents: documents.chatIndex,
                      catalog: projects.workspaceCatalog, catalogLoaded: projects.isLoaded && projects.loadError == nil,
                      catalogError: projects.loadError,
                      recordings: WorkspaceRecordings(
                        list: { id in
                            guard let library = state.library, projects.loadError == nil else { return [] }
                            return library.chatRecordings(for: id, snapshot: projects.snapshot)
                        },
                        availability: { id in
                            guard let library = state.library, library.hasScanned,
                                  projects.isLoaded, projects.loadError == nil else { return .loading }
                            let latest = library.summaries.lazy.filter { row in
                                (row.status != .ready || !row.hasTranscript) &&
                                    projects.snapshot.meetingProjects[row.id]?.contains(id) == true
                            }.map(\.startedAt).max()
                            return .scanned(latestUnavailable: latest)
                        },
                        transcript: { id, key in
                            guard let library = state.library, projects.loadError == nil else { return [] }
                            return library.chatTranscript(for: id, key: key, snapshot: projects.snapshot)
                        },
                        loadTranscript: { id, key in
                            guard let library = state.library, projects.isLoaded, projects.loadError == nil else { return [] }
                            let lines = try await library.loadChatTranscript(for: id, key: key, snapshot: projects.snapshot)
                            guard state.library === library, projects.isLoaded, projects.loadError == nil,
                                  projects.snapshot.meetingProjects[key]?.contains(id) == true else { return [] }
                            return lines
                        },
                        revision: { id, key in
                            guard let library = state.library, projects.isLoaded, projects.loadError == nil,
                                  projects.snapshot.meetingProjects[key]?.contains(id) == true else { return nil }
                            return library.transcriptIdentity(for: key).map(WorkspaceMemory.lineDigest)
                        },
                        updates: {
                            guard let library = state.library, library.hasScanned,
                                  projects.isLoaded, projects.loadError == nil else { return nil }
                            return library.summaries.compactMap { row in
                                guard row.status == .ready, row.hasTranscript else { return nil }
                                let record = WorkspaceRecording(id: row.id, name: row.title, date: row.startedAt)
                                return WorkspaceRecordingUpdate(recording: record, owners: projects.snapshot.meetingProjects[row.id] ?? [])
                            }
                        },
                        player: { project, id in
                            guard let library = state.library, projects.isLoaded, projects.loadError == nil,
                                  projects.snapshot.meetingProjects[id]?.contains(project) == true else { return nil }
                            return library.audioPlayer(for: id)
                        })) { destination in
            if let library = state.library {
                return AnyView(RecordPane(library: library, destination: destination)
                    .environment(\.memoryEditDrafts, memoryDrafts))
            }
            return AnyView(Text(state.configurationError ?? "Библиотека недоступна"))
        }.task {
            #if DEBUG
            if UnifiedRuntime.smoke {
                do { try await WorkspaceTestData.prepare(projects: projects, documents: documents) }
                catch { assertionFailure("Не удалось подготовить изолированный набор для UI-теста") }
            }
            #endif
            state.library?.reload()
            await projects.reload()
            await documents.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: KnowledgeIndexEvents.name)) { note in
            guard let change = note.userInfo?["change"] as? KnowledgeIndexChange else { return }
            if case .document = change { Task { await documents.reload() } }
        }
        .onReceive(MeetingProcessor.shared.$completedJobsCount.removeDuplicates().dropFirst()) { _ in
            state.library?.reload()
            Task { await projects.reload(); await documents.reload() }
        }
    }
}

extension MeetingLibrary {
    func chatRecordings(for project: UUID, snapshot: ProjectSnapshot) -> [WorkspaceRecording] {
        summaries.compactMap { row in
            guard row.status == .ready, row.hasTranscript,
                  snapshot.meetingProjects[row.id]?.contains(project) == true else { return nil }
            return WorkspaceRecording(id: row.id, name: row.title, date: row.startedAt, hasAudio: row.hasAudio)
        }
    }

    func chatTranscript(for project: UUID, key: String, snapshot: ProjectSnapshot) -> [WorkspaceLine] {
        // Revalidate persisted references before accessing any file, even after reassignment.
        guard chatRecordings(for: project, snapshot: snapshot).contains(where: { $0.id == key }) else { return [] }
        return chatLines(key)
    }

    func loadChatTranscript(for project: UUID, key: String, snapshot: ProjectSnapshot) async throws -> [WorkspaceLine] {
        try Task.checkCancellation()
        guard chatRecordings(for: project, snapshot: snapshot).contains(where: { $0.id == key }) else { return [] }
        let load = Task.detached(priority: .userInitiated) { [self] in
            try Task.checkCancellation()
            let lines = chatLines(key)
            try Task.checkCancellation()
            return lines
        }
        let result = try await withTaskCancellationHandler { try await load.value } onCancel: { load.cancel() }
        try Task.checkCancellation()
        return result
    }

    private nonisolated func chatLines(_ key: String) -> [WorkspaceLine] {
        guard let transcript = transcript(for: key), transcript.meetingId == key else { return [] }
        return transcript.segments.enumerated().compactMap { index, segment in
            guard segment.start.isFinite, (0...31_536_000).contains(segment.start),
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return WorkspaceLine(time: TranscriptMerger.timecode(segment.start),
                                 speaker: segment.speaker.displayName, text: segment.text,
                                 key: "\(segment.start)#\(index)", track: segment.speaker.track)
        }
    }
}

private struct RecordPane: View {
    let library: MeetingLibrary
    let destination: WorkspaceDestination
    private var isProject: Bool { switch destination { case .project, .projectSources, .memory: true; default: false } }
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Group {
            switch destination {
            case let .permissions(owners, initial):
                ProjectCloudSettings(projectIDs: owners, initialID: initial)
            case .preferences(let page):
                SettingsScreen(embedded: true, page: page)
            case .meetings, .unassigned:
                MeetingsScreen(scope: destination == .unassigned ? .inbox : .all, embedded: true,
                               onSettings: { WorkspaceAction.preferences(.agent) })
            case .sources:
                DocumentContentView(scope: .all)
            case .memory(let id):
                ProjectMemoryEntry(projectID: id, onSettings: { WorkspaceAction.preferences(.agent) })
            case .project(let id), .projectSources(let id):
                MeetingsScreen(scope: .project(id), embedded: true,
                               onSettings: { WorkspaceAction.preferences(.agent) },
                               showingDocuments: destination == .projectSources(id))
            }
        }
        .environment(\.palette, Palette.of(scheme))
        .environmentObject(library)
        .environmentObject(MeetingProcessor.shared)
        .environmentObject(RecordingState.shared)
        .environmentObject(ProjectLibrary.shared)
        .environmentObject(DocumentLibrary.shared)
        .task {
            guard destination == .sources || destination == .unassigned || isProject else { return }
            await ProjectLibrary.shared.reload()
            await DocumentLibrary.shared.reload()
        }
    }
}

@MainActor
final class AppLibraryState: ObservableObject {
    static let shared = AppLibraryState()
    let library: MeetingLibrary?
    let configurationError: String?
    init() {
        if AppRuntime.isTestHost && !AppRuntime.uiTestShell {
            library = nil; configurationError = nil; return
        }
        guard AppRuntime.profileFailure == nil else { library = nil; configurationError = AppRuntime.profileFailure; return }
        if AppRuntime.uiTestShell && !UITestSupport.prepareStorage() {
            library = nil
            configurationError = "Не удалось подготовить тестовый архив."
            return
        }
        configurationError = nil
        library = MeetingLibrary()
    }
}

/// Do not construct settings or processing UI in a unit-test host; the UI-test
/// shell (#105) builds the same production root over isolated storage.
struct ProductionRootView: View {
    @ObservedObject var library: MeetingLibrary
    @StateObject private var processor = MeetingProcessor.shared
    @StateObject private var recordingState = RecordingState.shared

    var body: some View {
        MainWindowView()
            .environmentObject(library)
            .environmentObject(processor)
            .environmentObject(recordingState)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var coordinator: AppCoordinator?
    private var recordingObserver: AnyCancellable?

    /// UI-test shell: раннер XCUITest запускает приложение в фоне; политика
    /// должна стать regular до создания первого окна WindowGroup, иначе
    /// стартовое окно не создаётся вовсе (applicationWillFinishLaunching —
    /// последняя точка до этого).
    func applicationWillFinishLaunching(_ notification: Notification) {
        if AppRuntime.uiTestShell { NSApp.setActivationPolicy(.regular) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard AppRuntime.profileFailure == nil else { NSApp.setActivationPolicy(.regular); return }
        DictationFeature.shared.openPreferences = { WorkspaceAction.preferences(.voice) }
        if UnifiedRuntime.smoke {
            DictationFeature.shared.configure(testDirectory: AppRuntime.testStorage)
            #if DEBUG
            SmokeEvidence.install()
            if AppRuntime.acceptance != nil || ProcessInfo.processInfo.environment["GOLOS_UI_RUNNER"] == "1" {
                UITestSupport.presentWindowIfNeeded()
            }
            #endif
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps:true)
            return
        }
        if AppRuntime.isTestHost {
            if CommandLine.arguments.contains("--verify-relaunch") {
                AppUpdateController.acknowledge()
                NSApp.terminate(nil)
                return
            }
            if AppRuntime.uiTestShell {
                UITestSupport.presentWindowIfNeeded()
            }
            return
        }
        let coordinator = AppCoordinator()
        self.coordinator = coordinator
        NSApp.setActivationPolicy(.regular)   // обычное приложение в Dock
        let rescued = StartupRescue.run()
        for dir in rescued {
            MeetingProcessor.shared.enqueue(.process(deleteShortAudio: true),
                                            id: dir.lastPathComponent, folder: dir)
        }
        if UnifiedRuntime.enabled {
            let voice = DictationFeature.shared
            recordingObserver = RecordingState.shared.$phase.sink { phase in
                switch phase {
                case .starting,.recording,.stopping: voice.meetingBusy(true)
                case .failed,.idle: voice.meetingBusy(false)
                }
            }
            voice.configure(speechModel: SpeechModels.gigaAM)
        }
        coordinator.start()
        ProductionIndexing.shared?.start()
        ProductionAssignments.shared?.start()
        ProductionMemoryQueue.shared?.start()
        ProductionArchive.shared?.start()
        if UnifiedRuntime.enabled {
            DispatchQueue.main.async { AppUpdateController.shared.start() }
        }
        if ProcessInfo.processInfo.environment["GOLOS_MEET_BACKFILL"] == "1" {
            Backfill.run()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !AppRuntime.isTestHost else { return }
        guard AppRuntime.profileFailure == nil else { return }
        if UnifiedRuntime.enabled { DictationFeature.shared.terminate() }
        coordinator?.prepareForTermination()
        ProductionMemoryQueue.shared?.stop()
        ProductionAssignments.shared?.stop()
        ProductionIndexing.shared?.stop()
        ProductionArchive.shared?.stop()
    }

    /// The status item, quick question and explicitly enabled dictation
    /// continue to work with the main window closed. Only Quit ends the app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Клик по значку в Dock при закрытом окне — воссоздать окно WindowGroup.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if UnifiedRuntime.enabled { WorkspaceAction.show(); return false }
        return true
    }

    /// Выход во время записи: дописать WAV-заголовки и закрыть meta (миллисекунды),
    /// потом отпустить приложение. Если финализация не уложилась в ~3 с (зависший диск) —
    /// отпускаем всё равно: недописанную запись спасёт StartupRescue при следующем запуске.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if UnifiedRuntime.enabled, !WorkspaceAction.mayQuit() { return .terminateCancel }
        if UnifiedRuntime.enabled, AppUpdateController.shared.deferQuit({
            if self.finishQuit(sender) == .terminateNow {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }) { return .terminateLater }
        return finishQuit(sender)
    }

    private func finishQuit(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !AppRuntime.isTestHost else { return .terminateNow }
        guard AppRuntime.profileFailure == nil else { return .terminateNow }
        ProductionMemoryQueue.shared?.stop()
        ProductionArchive.shared?.stop()
        coordinator?.prepareForTermination()
        guard let coordinator, coordinator.recorder.isRecording else { return .terminateNow }
        let recorder = coordinator.recorder
        Task { @MainActor in
            // Race «финализация против таймаута»: withTaskGroup не годится —
            // он ждёт ВСЕХ детей, а finalize не проверяет отмену.
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeGuard = ResumeOnceGuard(continuation: cont)
                Task { @MainActor in
                    await recorder.finalizeActive(endedAt: Date(), preserveAudio: true)
                    resumeGuard.resume()
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    resumeGuard.resume()
                }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Резюмирует continuation ровно один раз — обе стороны гонки (finalize/таймаут)
/// зовут `resume()`, побеждает первая; хранится на MainActor, гонки за флагом нет.
@MainActor
private final class ResumeOnceGuard {
    private var continuation: CheckedContinuation<Void, Never>?

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }
}

enum UnifiedRuntime {
    static var smoke: Bool {
        AppRuntime.uiTestShell && (AppRuntime.acceptance != nil || ProcessInfo.processInfo.environment["GOLOS_UNIFIED_UI"] == "1")
    }
    static var enabled: Bool {
        if smoke { return true }
        guard !AppRuntime.isTestHost, case .success(.normal) = AppRuntime.profileResolution else { return false }
        return true
    }
}
