import XCTest
@testable import WorkspaceKit

final class PaletteSelectionTests: XCTestCase {
  func testReturnNeverSwitchesToNeighbourWhenSourceWasReplaced() {
    let project = UUID()
    let call = WorkspaceRecording(id: "A", name: "Итоги", date: .distantPast)
    let line = WorkspaceLine(time: "00:10", speaker: "Я", text: "План", key: "10.4#1")
    let link = Attachment(call, line: line, revision: "original")
    let first = PaletteSelection(project: project, query: "план", key: .source(link))
    let other = WorkspaceRecording(id: "B", name: "Итоги", date: .distantPast)
    let second = PaletteSelection(project: project, query: "план", key: .source(Attachment(other, line: line, revision: "original")))
    XCTAssertEqual(first.index(in: [first, second]), 0)
    XCTAssertNil(first.index(in: [second]))
    XCTAssertNil(first.index(in: []))
    XCTAssertEqual(second.index(in: [second]), 0)
    XCTAssertEqual(first.index(in: [second, first]), 1)
    var replacement = link
    replacement.transcriptRevision = "replacement"
    XCTAssertNil(first.index(in: [.init(project: project, query: "план", key: .source(replacement))]))
    replacement = link
    replacement.segmentKey = "10.9#2"
    XCTAssertNil(first.index(in: [.init(project: project, query: "план", key: .source(replacement))]))
    replacement = link
    replacement.ownerID = UUID()
    XCTAssertNil(first.index(in: [.init(project: project, query: "план", key: .source(replacement))]))
  }

  func testSameDisplayNameOrNumericIDCannotRedirectAcrossKindsQueriesAndProjects() {
    let project = UUID()
    let selection = PaletteSelection(project: project, query: "Задача", key: .task(7))
    XCTAssertNil(selection.index(in: [
      .init(project: project, query: "Задача", key: .thread(7)),
      .init(project: project, query: "Задача", key: .task(8)),
      .init(project: UUID(), query: "Задача", key: .task(7)),
      .init(project: project, query: "Задача 2", key: .task(7))
    ]))
  }
}
