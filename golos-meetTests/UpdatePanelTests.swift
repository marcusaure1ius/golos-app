import AppKit
import SwiftUI
import AppUpdates
import Testing
@testable import golos_meet

@MainActor @Suite struct UpdatePanelTests {
    private func release(_ notes: String) throws -> Release {
        let assets: [[String: Any]] = [Release.archive, Release.signature].enumerated().map { index, name in
            ["name": name, "id": index + 1, "size": index == 0 ? 35253887 : 1024,
             "state": "uploaded", "digest": "sha256:" + String(repeating: "a", count: 64)]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v1.0.2", "draft": false, "prerelease": false, "body": notes, "assets": assets
        ])
        let result = try Release.newer(in: data, than: ReleaseVersion("1.0.1")!)
        return try #require(result)
    }

    @Test func updaterReadsAndWritesOnlyTheHostTestDomain() throws {
        guard case .testing = AppRuntime.requireProfile() else {
            Issue.record("Тест требует изолированного профиля")
            return
        }
        let store = AppPreferences.current
        let key = "updates.automatic"
        let old = store.object(forKey: key)
        defer { if let old { store.set(old, forKey: key) } else { store.removeObject(forKey: key) } }
        store.set(false, forKey: key)
        let controller = AppUpdateController()
        #expect(!controller.automatic)
        controller.automatic = true
        #expect(store.bool(forKey: key))
        #expect(AppUpdateController().automatic)
    }

    @Test func panelFollowsNotesAndBoundsOverflow() async throws {
        let controller = AppUpdateController()
        let panel = controller.makeWindow()
        defer { panel.close() }
        let view = try #require(panel.contentView)
        let sentence = "Окно обновлений теперь подстраивается под длину описания. Кнопки всегда остаются на виду."
        let paragraph = "Теперь «Голос» сам проверяет наличие обновлений. В меню приложения можно посмотреть, что изменилось, и выбрать время перезапуска.\n\nПеред установкой «Голос» проверяет подпись сборки и ждёт завершения записи и диктовки."
        var heights = [CGFloat]()
        for (name, notes) in [("short", sentence), ("previous", paragraph),
                              ("medium", Array(repeating: "Строка описания", count: 10).joined(separator: "\n")),
                              ("long", String(repeating: paragraph + "\n", count: 6)), ("again", sentence)] {
            // SwiftUI may update the hosting view on a later AppKit turn.
            // Wait for an actual resize, independently of the expected height.
            let before = view.bounds.height
            controller.finishCheck(with: try release(notes))
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                try await Task.sleep(for: .milliseconds(5))
                panel.layoutIfNeeded()
                view.layoutSubtreeIfNeeded()
            } while before == view.bounds.height && ContinuousClock.now < deadline
            #expect(view.bounds.height != before, "Окно не изменило размер для описания \(name)")
            #expect(abs(view.fittingSize.height - view.bounds.height) <= 1)
            heights.append(view.bounds.height)
            if let path = ProcessInfo.processInfo.environment["GOLOS_PANEL_RENDER"] {
                for dark in [false, true] {
                    panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    view.layoutSubtreeIfNeeded()
                    let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let url = URL(fileURLWithPath: path).appendingPathComponent(name + (dark ? "-dark.png" : ".png"))
                    try #require(rep.representation(using: .png, properties: [:])).write(to: url)
                }
            }
        }
        #expect(heights[1] >= heights[0] + 30)
        #expect(heights[2] >= heights[0] + 120)
        #expect(heights[3] > heights[2] && heights[3] <= 530)
        // AppKit rounds the hosting size when switching between display scales or appearances.
        #expect(abs(heights[4] - heights[0]) <= 1)
    }
}


@MainActor @Suite struct UpdateProgressRenderTests {
    @Test func progressFitsActionRow() throws {
        let phases: [UpdateProgress] = [.connecting, .downloading(0, total: 35253887),
            .downloading(14_892_384, total: 35_253_887), .verifying, .unpacking, .validating, .restarting]
        for dark in [false, true] {
            let content = VStack(spacing: 14) {
                ForEach(phases.indices, id: \.self) { index in
                    UpdateProgressRow(progress: phases[index], cancel: {})
                }
            }.font(.system(size: 13)).padding(24).frame(width: 530)
                .background(dark ? Color.black : .white).environment(\.colorScheme, dark ? .dark : .light)
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            #expect(view.bounds.height <= 48 + 6 * 14 + 7 * 34)
            if let path = ProcessInfo.processInfo.environment["GOLOS_PANEL_RENDER"] {
                let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let url = URL(fileURLWithPath: path).appendingPathComponent(dark ? "progress-dark.png" : "progress.png")
                try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            }
        }
    }
}
