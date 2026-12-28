import AppKit
import SwiftUI
import XCTest
@testable import WorkspaceKit

final class ThemeSwatchTests: XCTestCase {
  @MainActor func testBothHalvesAreOpaqueAtTheTopAndBottom() throws {
    for scale in [1, 2] {
      for theme in ["Светлая", "Тёмная", "Системная"] {
        let renderer = ImageRenderer(content: WorkspaceThemeSwatch(theme: theme, selected: true))
        renderer.scale = CGFloat(scale)
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        XCTAssertEqual(bitmap.pixelsWide, 74 * scale)
        XCTAssertEqual(bitmap.pixelsHigh, 51 * scale)
        for x in [23, 56] {
          let dark = theme == "Тёмная" || (theme == "Системная" && x > 37)
          for y in [6, 44] {
            let pixel = try XCTUnwrap(bitmap.colorAt(x: x * scale, y: y * scale)?.usingColorSpace(.sRGB))
            let point = "\(theme) \(x),\(y) @\(scale)x"
            XCTAssertGreaterThan(pixel.alphaComponent, 0.99, point)
            if dark { XCTAssertLessThan(pixel.redComponent, 0.2, point) }
            else { XCTAssertGreaterThan(pixel.redComponent, 0.92, point) }
          }
        }
      }
    }
  }
}
