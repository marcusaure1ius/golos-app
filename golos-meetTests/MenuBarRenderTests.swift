import AppKit
import Foundation
import Testing
import WorkspaceKit
@testable import golos_meet

/// Explicit UI preview in the isolated host; no detector, audio or network.
/// TEST_RUNNER_GOLOS_MEET_MENU_PREVIEW=1 xcodebuild test ... -only-testing:golos-meetTests/MenuBarRenderTests
@MainActor
@Suite struct MenuBarRenderTests {
    @Test func changedModeDoesNotSubmitPreviouslyLocalDraft() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("synthetic".utf8).write(to: root.appendingPathComponent("dsh-patch.yml"))
        let runtime = try #require(DshAgentRuntime(root: root))
        @MainActor final class Fixture { var available = false }
        let key = Fixture()
        let model = AgentChatModel(library: MeetingLibrary(root: root), runtime: runtime,
                                   runtimeAPIKey: { key.available ? "synthetic" : "" })
        model.draft = "Только локально"
        key.available = true
        model.send()
        #expect(model.modeDescription.contains("Живой агент"))
        #expect(model.draft == "Только локально")
        #expect(model.items.isEmpty)
        #expect(!model.isThinking)
    }

    @Test func recordedTranscriptChecksCurrentMembershipAndIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = folder.appendingPathComponent("transcript.json")
        let line = TranscriptSegment(start: 1985, end: 1988, speaker: .me, text: "Договорились")
        try JSONEncoder().encode(Transcript(meetingId: "sample", asrModel: "test", segments: [line])).write(to: url)
        let library = MeetingLibrary(root: root)
        library.reload()
        let stamp = try #require(library.transcriptIdentity(for: "sample"))
        #expect(library.transcriptIdentity(for: "../sample") == nil)
        #expect(library.transcriptIdentity(for: "missing") == nil)
        try Data(contentsOf: url).write(to: url, options: .atomic)
        let replacement = try #require(library.transcriptIdentity(for: "sample"))
        #expect(stamp != replacement)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("redirect"), withDestinationURL: folder)
        #expect(library.transcriptIdentity(for: "redirect") == nil)
        let a = UUID(), b = UUID()
        var snapshot = ProjectSnapshot()
        snapshot.meetingProjects["sample"] = [a]
        #expect(library.chatTranscript(for: a, key: "sample", snapshot: snapshot).count == 1)
        let long = TranscriptSegment(start: 3692.4, end: 3693, speaker: .participants, text: "Итог")
        try JSONEncoder().encode(Transcript(meetingId: "sample", asrModel: "test", segments: [long])).write(to: url)
        let item = try #require(library.chatTranscript(for: a, key: "sample", snapshot: snapshot).first)
        #expect(item.time == "1:01:32")
        #expect(item.track == .participants)
        let loaded = try await library.loadChatTranscript(for: a, key: "sample", snapshot: snapshot)
        #expect(loaded.count == 1)
        #expect(loaded.first?.time == "1:01:32")
        #expect(loaded.first?.track == .participants)
        #expect(library.chatRecordings(for: b, snapshot: snapshot).isEmpty)
        snapshot.meetingProjects["sample"] = [b]
        #expect(library.chatTranscript(for: a, key: "sample", snapshot: snapshot).isEmpty)
        #expect(try await library.loadChatTranscript(for: a, key: "sample", snapshot: snapshot).isEmpty)
        try JSONEncoder().encode(Transcript(meetingId: "other", asrModel: "test", segments: [line])).write(to: url)
        #expect(library.chatTranscript(for: b, key: "sample", snapshot: snapshot).isEmpty)
        #expect(try await library.loadChatTranscript(for: b, key: "sample", snapshot: snapshot).isEmpty)
    }

    @Test func transparentStatusGlyph() throws {
        let image = MenuBarController.statusIcon()
        #expect(image.isTemplate)
        #expect(image.accessibilityDescription == "Голос")
        #expect(image.size == NSSize(width: 19, height: 19))
        for scale in [1, 2] {
            let side = 19 * scale
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side,
                pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = image.size
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(origin: .zero, size: image.size))
            NSGraphicsContext.restoreGraphicsState()
            let ink = (0..<side).flatMap { y in
                (0..<side).map { x in bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0 }
            }.reduce(0, +) / CGFloat(side * side)
            #expect(ink > 0.20 && ink < 0.46)
            #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
            #expect(bitmap.colorAt(x: 4 * scale, y: 10 * scale)?.alphaComponent == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_MEET_MENU_PREVIEW"] == "1"))
    func unifiedButtonOpensQuestionAndKeepsCaptureActions() throws {
        var questions = 0, toggles = 0
        let controller = MenuBarController(onToggleRecording: { toggles += 1 }, onOpenWindow: {},
                                           onQuit: {}, onQuestion: { questions += 1 })
        controller.install()
        defer { controller.uninstall() }
        let item = try #require(controller.statusItem)
        let button = try #require(item.button)
        let image = try #require(button.image)
        let menu = try #require(controller.actionsMenu)
        #expect(item.menu == nil)
        #expect(menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
                == ["Открыть Голос", "Настройки диктовки…", "Записать встречу", "Выйти"])
        let settings = try #require(menu.item(withTitle: "Настройки диктовки…"))
        #expect(settings.action == NSSelectorFromString("voiceSettings"))
        #expect(settings.target === controller)
        button.performClick(nil)
        #expect(questions == 1 && toggles == 0)
        let warning = "Автозапись недоступна: не удалось прочитать настройки"
        controller.render(.from(live: nil, now: Date(), detectionLine: warning))
        #expect(button.toolTip?.contains(warning) == true)
        controller.render(.from(live: nil, now: Date()))
        #expect(button.toolTip?.contains(warning) == false)
        let index = menu.indexOfItem(withTitle: "Записать встречу")
        try #require(index >= 0)
        menu.performActionForItem(at: index)
        #expect(toggles == 1)
        let now = Date()
        controller.render(.from(live: .init(id: "test", startedAt: now, isManual: true), now: now))
        #expect(menu.items[index].title == "Остановить запись")
        #expect(button.image === image)
        #expect(!button.title.isEmpty)
        controller.uninstall()
        #expect(controller.actionsMenu == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_MEET_MENU_PREVIEW"] == "1"))
    func nativeMenuConstructionAndRendering() throws {
        #expect(AppRuntime.isTestHost)
        let controller = MenuBarController(onToggleRecording: {}, onOpenWindow: {}, onQuit: {})
        controller.install()
        defer { controller.uninstall() }
        let item = try #require(controller.statusItem)
        controller.install()
        #expect(controller.statusItem === item)
        #expect(item.isVisible)
        let now = Date()
        let live = RecordingState.Live(id: "synthetic", startedAt: now.addingTimeInterval(-65), isManual: true)
        let states = [
            MenuBarModel.from(live: nil, now: now, phase: .starting, microphone: .ready, system: .waiting),
            MenuBarModel.from(live: live, now: now, phase: .recording),
            MenuBarModel.from(live: live, now: now, phase: .stopping),
            MenuBarModel.from(live: nil, now: now, phase: .failed("Запись прервана. Проверьте разрешения и свободное место."),
                              microphone: .stopped, system: .failed),
        ]
        let apiStates = [
            MenuBarModel.from(live: live, now: now, phase: .recording, detectionLine: "API Толка: сеть недоступна, участие неизвестно"),
            MenuBarModel.from(live: nil, now: now, phase: .idle, detectionLine: "API Толка: ожидаем свежий ответ…"),
        ]
        let idle = MenuBarModel.from(live: nil, now: now)
        for model in [idle] + states + apiStates + [idle] {
            controller.render(model)
            #expect(item.button?.image?.isTemplate == true)
            #expect(item.button?.imagePosition == (model.buttonTitle.isEmpty ? .imageOnly : .imageLeading))
            #expect(item.length == (model.buttonTitle.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength))
            #expect(controller.statusItem?.button?.title == (model.buttonTitle.isEmpty ? "" : " \(model.buttonTitle)"))
            #expect(controller.statusItem?.menu?.items[0].title == model.statusLine)
            #expect(controller.statusItem?.menu?.items[1].title == model.tracksLine)
            #expect(controller.statusItem?.menu?.items[2].title == model.detectionLine)
            #expect(controller.statusItem?.menu?.items[2].isHidden == (model.detectionLine.isEmpty || model.detectionLine == model.statusLine))
            #expect(controller.statusItem?.menu?.items[4].isEnabled == model.canToggle)
        }
        let menu = try #require(controller.statusItem?.menu)
        #expect(menu.size.width > 0)
        #expect(menu.size.height > 0)
    }
}
