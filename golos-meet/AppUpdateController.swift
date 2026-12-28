import AppKit
import AppUpdates
import DictationKit
import SwiftUI
import WorkspaceKit

@MainActor @Observable
final class AppUpdateController: NSObject, NSWindowDelegate {
    static let shared = AppUpdateController()
    let current = ReleaseVersion.installed()
    private(set) var available: Release?
    private(set) var checking = false
    private(set) var error: String?
    private(set) var progress: UpdateProgress?
    var installing: Bool { progress != nil }
    private var transfer: Task<Installation, Error>?
    private var pendingQuit: (() -> Void)?
    private var window: NSWindow?
    private var timer: Timer?
    private var pendingOffer = false
    var automatic = UserDefaults.standard.object(forKey: "updates.automatic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "updates.automatic") }
    }
    var previews = UserDefaults.standard.object(forKey: "updates.preview") as? Bool ??
        (Bundle.main.object(forInfoDictionaryKey: "GolosPreviewUpdates") as? Bool ?? false) {
        didSet {
            UserDefaults.standard.set(previews, forKey: "updates.preview")
            available = nil
            check()
        }
    }

    static func acknowledge() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--confirm-update"), args.indices.contains(i+1),
              let nonce = UUID(uuidString: args[i+1]), let version = ReleaseVersion.installed(),
              let job = try? Installation(target: Bundle.main.bundleURL, version: version, nonce: nonce) else { return }
        try? job.acknowledge()
    }

    func start() {
        guard current != nil, FileManager.default.isExecutableFile(atPath:
            Bundle.main.bundleURL.appendingPathComponent(Release.helper).path) else { return }
        if CommandLine.arguments.contains("--update-rolled-back") {
            error = "Не удалось запустить обновление. Сохранена предыдущая версия."
            present()
        } else {
            Self.acknowledge()
            periodicCheck()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in
            Task { @MainActor in AppUpdateController.shared.periodicCheck() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(offerIfReady),
                                              name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func offerIfReady() {
        guard pendingOffer, automatic, NSApp.isActive, !installing, available != nil,
              blocker == nil, NSApp.modalWindow == nil, NSApp.mainWindow?.attachedSheet == nil else { return }
        pendingOffer = false
        present()
    }

    private func periodicCheck() {
        let last = UserDefaults.standard.double(forKey: "updates.checked")
        guard automatic, Date().timeIntervalSince1970 - last > 86400, window?.isVisible != true else { return }
        check(background: true)
    }

    func check(background: Bool = false) {
        if !background { pendingOffer = false; present() }
        guard !checking, !installing else { return }
        guard let current else { error = "Для этой сборки обновления недоступны."; return }
        error = nil
        available = nil
        checking = true
        let includePreviews = previews
        Task {
            do {
                let release = try await Task.detached(priority: .utility) {
                    try GitHubUpdates.check(current: current, previews: includePreviews)
                }.value
                finishCheck(with: release)
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "updates.checked")
                if background && automatic && available != nil && window?.isVisible != true {
                    pendingOffer = true
                    offerIfReady()
                }
            } catch { checking = false; self.error = error.localizedDescription }
        }
    }

    func finishCheck(with release: Release?) {
        available = release
        checking = false
    }

    private var blocker: String? {
        switch RecordingState.shared.phase {
        case .starting, .recording, .stopping: return "Сначала завершите запись встречи."
        case .idle, .failed: break
        }
        if DictationFeature.shared.isCapturingOrTranscribing { return "Сначала завершите диктовку или проверку микрофона." }
        if MeetingProcessor.shared.activeJob != nil || !MeetingProcessor.shared.queuedJobs.isEmpty {
            return "Дождитесь завершения обработки встреч."
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: Release.identifier).contains(where: {
            !$0.isTerminated && $0.processIdentifier != getpid()
        }) { return "Закройте другие копии «Голоса» и повторите попытку." }
        return nil
    }

    func install() {
        guard let release = available, !checking, !installing else { return }
        if let blocker { error = blocker; return }
        error = nil
        progress = .connecting
        let app = Bundle.main.bundleURL
        let (events, reporter) = AsyncStream<UpdateProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let download = Task.detached(priority: .userInitiated) {
            defer { reporter.finish() }
            return try Installation.download(release, to: app) { reporter.yield($0) }
        }
        transfer = download
        Task {
            for await event in events { progress = event }
            do {
                let job = try await download.value
                do {
                    if download.isCancelled { throw CancellationError() }
                    if let blocker { throw UpdateFailure(blocker) }
                    guard WorkspaceAction.readyForUpdate() else {
                        throw UpdateFailure("Проект ещё не сохранён. Проверьте изменения перед перезапуском.")
                    }
                    let worker = Process()
                    worker.executableURL = job.helper
                    worker.arguments = [String(getpid()), job.version.description, job.nonce.uuidString]
                    worker.standardInput = FileHandle.nullDevice
                    worker.standardOutput = FileHandle.nullDevice
                    worker.standardError = FileHandle.nullDevice
                    worker.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                    try worker.run()
                } catch {
                    try? FileManager.default.removeItem(at: job.staging)
                    throw error
                }
                transfer = nil
                progress = .restarting
                NSApp.terminate(nil)
            } catch {
                transfer = nil
                progress = nil
                self.error = download.isCancelled ? nil : error.localizedDescription
                let quit = pendingQuit
                pendingQuit = nil
                quit?()
            }
        }
    }

    func cancel() { transfer?.cancel() }
    func deferQuit(_ resume: @escaping () -> Void) -> Bool {
        guard let transfer else { return false }
        pendingQuit = resume
        transfer.cancel()
        return true
    }

    func makeWindow() -> NSWindow {
        let host = NSHostingView(rootView: UpdatePanel(controller: self))
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = "Обновления Голоса"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        panel.contentView = host
        panel.center()
        return panel
    }

    private func present() {
        if window == nil { window = makeWindow() }
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !installing }
    func dismiss() { if !installing { window?.close() } }
}

private struct UpdatePanel: View {
    @Bindable var controller: AppUpdateController
    private let notesLimit: CGFloat = 246
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 50, height: 50)
                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.available.map { "Доступен Голос \($0.version.label)" } ?? "Обновления Голоса")
                        .font(.system(size: 20, weight: .semibold))
                    HStack(spacing: 8) {
                        Text("Установлена версия \(controller.current?.description ?? "—")")
                        if let release = controller.available {
                            Text("·  \(release.size)")
                            if release.preview { Text("·  Тестовая") }
                        }
                    }.foregroundStyle(.secondary)
                }
            }
            if let release = controller.available {
                let notes = Text(verbatim: release.notes).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    notes
                    ScrollView { notes.padding(.trailing, 14) }
                        .frame(height: notesLimit)
                        .scrollIndicatorsFlash(onAppear: true)
                        .id(release.version.description)
                }.frame(maxHeight: notesLimit)
            } else if controller.checking {
                HStack { ProgressView().controlSize(.small); Text("Проверяем обновления…") }
            } else if controller.error == nil {
                Text("У вас последняя версия «Голоса».")
            }
            if let error = controller.error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack(spacing: 16) {
                Toggle("Проверять автоматически", isOn: $controller.automatic)
                Toggle("Тестовые версии", isOn: $controller.previews)
            }.disabled(controller.installing || controller.checking)
            HStack {
                if let progress = controller.progress {
                    UpdateProgressRow(progress: progress) { controller.cancel() }
                } else {
                    if let release = controller.available {
                        Button("Что изменилось ↗") { NSWorkspace.shared.open(release.page) }.buttonStyle(.plain)
                    }
                    Spacer()
                    Button(controller.available == nil ? "Закрыть" : "Позже") { controller.dismiss() }
                        .keyboardShortcut(.cancelAction)
                    if controller.available != nil {
                        Button("Обновить и перезапустить") { controller.install() }.buttonStyle(UpdateButton(primary: true))
                    } else if controller.error != nil {
                        Button("Повторить") { controller.check() }.buttonStyle(UpdateButton(primary: true))
                    }
                }
            }.buttonStyle(UpdateButton(primary: false))
        }.font(.system(size: 13)).padding([.horizontal, .bottom], 24).padding(.top, 14)
            .frame(width: 530).fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct UpdateProgressRow: View {
    let progress: UpdateProgress
    let cancel: () -> Void

    private var label: String {
        switch progress {
        case .connecting: "Подключаемся к GitHub…"
        case .downloading: "Начинаем загрузку…"
        case .verifying: "Проверяем подпись архива…"
        case .unpacking: "Распаковываем обновление…"
        case .validating: "Проверяем приложение…"
        case .restarting: "Перезапускаем «Голос»…"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            if case let .downloading(bytes, total) = progress, bytes > 0 {
                let fraction = Double(bytes) / Double(total)
                VStack(spacing: 4) {
                    HStack {
                        Text("Загружено \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) из \(ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file))")
                        Spacer()
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                    }.monospacedDigit()
                    ProgressView(value: fraction).progressViewStyle(.linear)
                }
            } else {
                ProgressView().controlSize(.small)
                Text(label)
                Spacer()
            }
            if progress != .restarting {
                Button("Отменить", action: cancel).buttonStyle(UpdateButton(primary: false))
            }
        }.frame(minHeight: 32)
    }
}

private struct UpdateButton: ButtonStyle {
    let primary: Bool
    @Environment(\.colorScheme) var scheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 14).frame(height: 32)
            .foregroundStyle(primary ? (scheme == .dark ? Color.black : .white) : Color.primary)
            .background(primary ? Color.primary : Color.primary.opacity(0.07), in: Capsule())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}
