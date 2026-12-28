import Foundation
import XCTest
@testable import WorkspaceKit

final class SourceActionTests: XCTestCase {
  @MainActor func testRecordingIsRevalidatedAndTaskRequiresConfirmation() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let catalog = WorkspaceCatalog { _ in [] }
    let library = Library(location: url, catalog: catalog)
    defer { library.pending?.cancel(); try? FileManager.default.removeItem(at: url) }
    let a = WorkspaceProject(id: UUID(), name: "Поставка")
    let b = WorkspaceProject(id: UUID(), name: "Финансы")
    library.synchronize([a, b])
    let recording = WorkspaceRecording(id: "meeting", name: "О поставке", date: Date())
    var owners: Set<UUID> = [a.id, b.id]
    for item in library.projects {
      item.recordingSource = WorkspaceRecordings(list: { owners.contains($0) ? [recording] : [] })
    }
    let general = SourceActions(library: library, projectID: nil)
    let local = SourceActions(library: library, projectID: a.id)
    let action = SourceAction.recording(recording.id)
    XCTAssertEqual(general.destinations(for: action).count, 2)
    XCTAssertEqual(local.destinations(for: action).map(\.uid), [a.id])
    let first = try XCTUnwrap(library.projects.first { $0.uid == a.id })
    first.replyMode = .direct
    first.threads[0].draft = "Когда?"
    general.run(action, project: a.id)
    XCTAssertEqual(library.m.uid, a.id)
    XCTAssertEqual(library.m.threads[0].draft, "Когда?")
    XCTAssertEqual(library.m.replyMode, .local)
    XCTAssertEqual(library.m.threads[0].attachments.map(\.recordingID), [recording.id])
    let id = UUID()
    let point = SourceAction.actionPoint(recording: recording.id, id: id, title: "Согласовать сроки", assignee: " Мария   Волкова ")
    general.run(point, project: a.id)
    XCTAssertTrue(first.adding)
    XCTAssertTrue(first.work.isEmpty)
    XCTAssertEqual(first.draftTask, "Согласовать сроки")
    XCTAssertEqual(first.taskDraft.assignee, "Мария Волкова")
    XCTAssertEqual(first.links.first?.recordingID, recording.id)
    first.create()
    XCTAssertEqual(first.work.first?.origin, id)
    XCTAssertEqual(first.work.first?.links?.first?.recordingID, recording.id)
    general.run(point, project: a.id)
    XCTAssertFalse(first.adding)
    XCTAssertEqual(first.pane, .task)
    XCTAssertEqual(first.work.count, 1)
    owners.remove(b.id)
    general.run(point, project: b.id)
    XCTAssertEqual(library.m.uid, a.id)
    XCTAssertFalse(library.m.warning.isEmpty)
    XCTAssertEqual(general.destinations(for: action).count, 1)
  }

  @MainActor func testDocumentVersionChangeRefusesStaleAction() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let library = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { library.pending?.cancel(); try? FileManager.default.removeItem(at: url) }
    let a = WorkspaceProject(id: UUID(), name: "Бюджет")
    library.synchronize([a])
    let doc = WorkspaceDocument(id: UUID(), version: UUID(), title: "Условия", filename: "doc.md")
    let new = WorkspaceDocument(id: doc.id, version: UUID(), title: doc.title, filename: doc.filename)
    let actions = SourceActions(library: library, projectID: a.id)
    library.syncDocuments([a.id: [doc]])
    XCTAssertEqual(actions.destinations(for: .document(doc)).map(\.uid), [a.id])
    library.syncDocuments([a.id: [new]])
    actions.run(.document(doc), project: a.id)
    XCTAssertTrue(library.m.threads[0].attachments.isEmpty)
    actions.run(.document(new), project: a.id)
    XCTAssertEqual(library.m.threads[0].attachments.first?.document, new)
    XCTAssertTrue(library.m.threads[0].messages.isEmpty)
  }
}
