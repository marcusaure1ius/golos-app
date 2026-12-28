import AppKit
import SwiftUI
import XCTest
@testable import WorkspaceKit

@MainActor final class DraftViewportTests: XCTestCase {
  private func input(in view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, field.isEditable { return field }
    for child in view.subviews {
      if let field = input(in: child) { return field }
    }
    return nil
  }

  func testPasteInEmptyComposerKeepsFinalLineVisibleWithoutMovingSelection() async throws {
    _ = NSApplication.shared
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(location: url.appendingPathComponent("Workspace.json"))
    library.url = nil
    let m = library.m
    m.save = nil
    m.newChat()
    let chat = Chat(nav: true).environment(m).environment(library).environment(Layers())
      .frame(width: 712, height: 635)
    let view = NSHostingView(rootView: chat)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 712, height: 635),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    library.window = window
    defer {
      window.makeFirstResponder(nil)
      window.contentView = nil
      window.close()
    }
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    let field = try XCTUnwrap(input(in: view))
    let emptyTop = field.convert(field.bounds, to: nil).maxY
    let emptyHeight = field.bounds.height
    XCTAssertGreaterThan(emptyHeight, 0)
    XCTAssertTrue(window.makeFirstResponder(field))
    let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
    // A single paragraph grows the two-line composer without any explicit line breaks.
    let paragraph = String(repeating: "Уточни у команды, какую партию отправить на проверку. ", count: 17) + "Конец проверки."
    editor.insertText(paragraph, replacementRange: NSRange(location: 0, length: 0))
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(160))
    view.layoutSubtreeIfNeeded()
    XCTAssertEqual(m.threads[m.current].draft, paragraph)
    XCTAssertEqual(editor.selectedRange(), NSRange(location: paragraph.utf16.count, length: 0))
    XCTAssertGreaterThan(editor.bounds.height, editor.visibleRect.height)
    let expandedHeight = field.bounds.height
    XCTAssertGreaterThan(expandedHeight, emptyHeight)
    XCTAssertGreaterThanOrEqual(editor.visibleRect.maxY, editor.bounds.maxY - 1)
    // A later edit near the start must not be forced to the end of the draft.
    editor.setSelectedRange(NSRange(location: 0, length: 0))
    editor.insertText("Поставка. ", replacementRange: editor.selectedRange())
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(m.threads[m.current].draft, "Поставка. " + paragraph)
    XCTAssertEqual(editor.selectedRange().location, "Поставка. ".utf16.count)
    XCTAssertLessThanOrEqual(editor.visibleRect.minY, 1)

    // Clearing a long message and leaving the field should restore the original
    // two-line placeholder, without moving the top edge of the input.
    editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    XCTAssertTrue(window.makeFirstResponder(nil))
    view.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(120))
    view.layoutSubtreeIfNeeded()
    let cleared = try XCTUnwrap(input(in: view))
    XCTAssertTrue(m.threads[m.current].draft.isEmpty)
    // The natural NSTextField height may vary by font metric. Test the
    // visible top edge in window coordinates and that the editor shrank.
    XCTAssertGreaterThan(cleared.bounds.height, 0)
    XCTAssertLessThan(cleared.bounds.height, expandedHeight)
    XCTAssertEqual(cleared.convert(cleared.bounds, to: nil).maxY, emptyTop, accuracy: 0.5)
  }
}
