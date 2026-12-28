import AppKit
import XCTest

/// E-09, #105. Change the setting with the same controls as the user. Check
/// actual pixels after quitting, so a saved preference that the renderer
/// ignores cannot pass the test. Both colours must survive, on any system theme.
final class E09ThemePersistenceTests: GolosUITestCase {
    private let runID = "e09-" + String(UUID().uuidString.prefix(24))
    override var scenarioID: String { runID }
    override var isFreshLaunch: Bool { false }
    override var seed: String? { "workspace" }

    func testThemeChoiceSurvivesRelaunch() throws {
        continueAfterFailure = false
        let app = makeApp()
        app.launchEnvironment["GOLOS_UNIFIED_UI"] = "1"
        app.launchEnvironment["GOLOS_UI_RUNNER"] = "1"
        app.launch()
        addTeardownBlock { app.terminate() }
        XCTAssertTrue(app.buttons["Атлас"].firstMatch.waitForExistence(timeout: 15))

        for (name, dark) in [("Тёмная", true), ("Светлая", false)] {
            chooseCommand(app, "Проект", "Настройки")
            let appearance = app.buttons["Внешний вид"].firstMatch
            XCTAssertTrue(appearance.waitForExistence(timeout: 5))
            appearance.click()
            let choice = app.buttons[name].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            choice.click()
            try checkWindow(app, dark: dark, caption: "\(name) тема в настройках")
            app.buttons["Вернуться в приложение"].firstMatch.click()
            let project = dark ? "Берег" : "Атлас"
            let next = app.buttons[project].firstMatch
            XCTAssertTrue(next.waitForExistence(timeout: 8))
            next.click()
            XCTAssertTrue(app.staticTexts[project].firstMatch.waitForExistence(timeout: 5))
            try checkWindow(app, dark: dark, caption: "\(name) тема после смены проекта")
            chooseCommand(app, "Голос", "Завершить Голос")
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
            app.launch()
            XCTAssertTrue(app.buttons["Атлас"].firstMatch.waitForExistence(timeout: 15))
            try checkWindow(app, dark: dark, caption: "\(name) тема после перезапуска")
            XCTAssertTrue(app.staticTexts[project].firstMatch.waitForExistence(timeout: 5))
            chooseCommand(app, "Проект", "Настройки")
            XCTAssertTrue(appearance.waitForExistence(timeout: 5))
            appearance.click()
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            // A fallback to the system preference can look identical on this Mac.
            XCTAssertTrue(choice.isSelected)
            XCTAssertFalse(app.buttons["Системная"].firstMatch.isSelected)
            app.buttons["Вернуться в приложение"].firstMatch.click()
            XCTAssertTrue(app.staticTexts[project].firstMatch.waitForExistence(timeout: 5))
        }
    }

    private func checkWindow(_ app: XCUIApplication, dark: Bool, caption: String) throws {
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        let frame = window.screenshot()
        let attachment = XCTAttachment(screenshot: frame)
        attachment.name = caption
        attachment.lifetime = .keepAlways
        add(attachment)

        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: frame.pngRepresentation))
        XCTAssertGreaterThan(bitmap.pixelsWide, 500)
        XCTAssertGreaterThan(bitmap.pixelsHigh, 300)
        // Sample the interior on each side of the split, at either display
        // scale. Exclude the title bar, border, and transparent window shadow.
        for columns in [10..<26, 46..<86] {
            var matching = 0, samples = 0
            for x in columns {
                for y in stride(from: 16, to: 85, by: 2) {
                    let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide * x / 100,
                                                             y: bitmap.pixelsHigh * y / 100)?.usingColorSpace(.sRGB))
                    guard pixel.alphaComponent > 0.95 else { continue }
                    let level = (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
                    if dark ? (level > 0.02 && level < 0.35) : level > 0.75 { matching += 1 }
                    samples += 1
                }
            }
            XCTAssertGreaterThan(samples, 300, caption)
            XCTAssertGreaterThan(matching * 4, samples * 3, "\(caption) · \(columns) · \(matching)/\(samples)")
        }
    }
}
