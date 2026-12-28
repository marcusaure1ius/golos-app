import AppKit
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
            controller.finishCheck(with: try release(notes))
            await Task.yield()
            panel.layoutIfNeeded()
            view.layoutSubtreeIfNeeded()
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
