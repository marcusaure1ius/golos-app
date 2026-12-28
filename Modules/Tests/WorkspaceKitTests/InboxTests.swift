import Foundation
import XCTest
@testable import WorkspaceKit

final class InboxTests: XCTestCase {
  private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  override func tearDown() {
    try? FileManager.default.removeItem(at: url)
    super.tearDown()
  }

  @MainActor func testDeadlineInOtherProjectIsActionableAndNeverReplacesDraft() throws {
    let store = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { store.pending?.cancel() }
    let a = WorkspaceProject(id: UUID(), name: "Бюджет")
    let b = WorkspaceProject(id: UUID(), name: "Пилот")
    store.synchronize([a, b])
    let project = try XCTUnwrap(store.projects.first { $0.uid == a.id })
    let second = try XCTUnwrap(store.projects.firstIndex { $0.uid == b.id })
    store.updateDay(TaskDeadline.date("1 января 2027")!)
    project.threads[0].draft = "Дописать позже"
    project.work = [
      Work(id: 1, name: "Выплата", who: "Нина", due: "1 января 2027", prefix: "T"),
      Work(id: 2, name: "Смета", stage: .done, due: "1 января 2027"),
      Work(id: 3, name: "Презентация", due: "4 января 2027")
    ]
    store.move(second)
    XCTAssertEqual(store.unread, 1)
    let event = try XCTUnwrap(store.inboxEntries.first)
    XCTAssertEqual(event.owner?.uid, a.id)
    XCTAssertTrue(event.title.contains("Сегодня"))
    store.openEntry(event.id, discuss: true)
    store.openEntry(event.id, discuss: true)
    XCTAssertEqual(store.m.uid, a.id)
    XCTAssertEqual(store.unread, 0)
    XCTAssertEqual(project.threads.count, 2)
    XCTAssertEqual(project.threads[0].draft, "Дописать позже")
    XCTAssertEqual(project.threads[project.current].attachments.first?.taskID, 1)
    XCTAssertTrue(project.threads[project.current].alertText?.contains("Выплата") == true)
    project.threads[project.current].draft = "Кому поручили?"
    project.send()
    XCTAssertTrue(project.threads[project.current].messages.last?.answer.contains("Нина") == true)
    XCTAssertNotNil(project.threads[project.current].messages.last?.notice)
    store.updateDay(TaskDeadline.date("2 января 2027")!)
    XCTAssertEqual(store.unread, 1)
    let late = try XCTUnwrap(store.inboxEntries.first)
    XCTAssertNotEqual(late.id, event.id)
    store.inboxSettings.archived.insert(late.id)
    XCTAssertEqual(store.unread, 0)
    XCTAssertTrue(store.persist())
    let restored = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { restored.pending?.cancel() }
    restored.synchronize([a, b])
    restored.updateDay(store.today)
    XCTAssertTrue(restored.inboxSettings.archived.contains(late.id))
    XCTAssertEqual(restored.unread, 0)
    restored.inboxSettings.archived.remove(late.id)
    XCTAssertEqual(restored.unread, 1)
    restored.openEntry(late.id)
    XCTAssertEqual(restored.m.task.id, 1)
    XCTAssertEqual(restored.m.pane, .task)
    restored.m.moveTask(1, to: .done)
    XCTAssertTrue(restored.inboxEntries.isEmpty)
    restored.openEntry(late.id, discuss: true)
    XCTAssertEqual(restored.m.threads.count, 2)
  }

  @MainActor func testUnsentAlertTracksIdentityAndDetachingOrDeletingClearsNotice() throws {
    let store = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { store.pending?.cancel() }
    let project = store.m
    project.work = [Work(id: 1, name: "Чужая задача"), Work(id: 2, name: "Смета", due: TaskDeadline.string(store.today))]
    let row = try XCTUnwrap(store.inboxEntries.first)
    store.openEntry(row.id, discuss: true)
    project.threads[project.current].draft = "Уточнить"
    let token = project.threads[project.current].token
    project.assign("Мария", to: .existing(2))
    XCTAssertTrue(project.notice(for: project.threads[project.current])?.contains("Мария") == true)
    store.openEntry(row.id, discuss: true)
    XCTAssertEqual(project.threads[project.current].token, token)
    XCTAssertEqual(project.threads[project.current].draft, "Уточнить")
    project.threads[project.current].attachments.removeAll()
    XCTAssertNil(project.threads[project.current].alertText)
    XCTAssertNil(project.threads[project.current].alertID)
    store.openEntry(row.id, discuss: true)
    project.eraseTask(2)
    XCTAssertNil(project.threads[project.current].alertID)
    XCTAssertNil(project.threads[project.current].alertText)
    XCTAssertTrue(project.threads[project.current].attachments.isEmpty)
  }

  @MainActor func testLegacyAlertAfterUpdateFollowsOnlyItsOriginalTask() throws {
    let store = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { store.pending?.cancel() }
    let m = store.m
    m.work = [Work(id: 11, name: "Другая задача"), Work(id: 2, name: "Исходная", due: TaskDeadline.string(store.today))]
    let entry = try XCTUnwrap(store.inboxEntries.first)
    store.openEntry(entry.id, discuss: true)
    m.threads[m.current].alertID = nil
    m.threads[m.current].attachments.append(Attachment(m.work[0]))
    m.threads[m.current].draft = "Оставить текст"
    let saved = try JSONEncoder().encode(ProjectData(m))
    let copy = try JSONDecoder().decode(ProjectData.self, from: saved).restore()
    let i = copy.current
    XCTAssertEqual(copy.threads[i].alertID, entry.id)
    copy.renameTask(2, to: "Другое имя")
    XCTAssertEqual(copy.threads[i].attachments.first?.name, "Другое имя")
    XCTAssertTrue(copy.notice(for: copy.threads[i])?.contains("Другое имя") == true)
    copy.eraseTask(2)
    XCTAssertNil(copy.notice(for: copy.threads[i]))
    XCTAssertEqual(copy.threads[i].draft, "Оставить текст")
    XCTAssertEqual(copy.threads[i].attachments.map(\.taskID), [11])
  }

  @MainActor func testReadyRecordingsSkipHistoryAndRouteByCurrentMembership() throws {
    let store = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { store.pending?.cancel() }
    let a = WorkspaceProject(id: UUID(), name: "Первая команда")
    let b = WorkspaceProject(id: UUID(), name: "Вторая команда")
    store.synchronize([a, b])
    let old = WorkspaceRecording(id: "prev", name: "Архив", date: .distantPast)
    let new = WorkspaceRecording(id: "recent", name: "Созвон", date: Date())
    let base = WorkspaceRecordingUpdate(recording: old, owners: [])
    let ready = WorkspaceRecordingUpdate(recording: new, owners: [])
    store.updateRecordings(nil)
    XCTAssertNil(store.inboxSettings.priorRecordings)
    store.updateRecordings([base])
    XCTAssertEqual(store.unread, 0)
    store.updateRecordings([base, ready])
    let row = try XCTUnwrap(store.inboxEntries.first)
    XCTAssertNil(row.owner)
    store.openEntry(row.id)
    XCTAssertEqual(store.m.material, .unassigned)
    XCTAssertEqual(store.m.materialNavigation.meetingID, "recent")
    XCTAssertEqual(store.unread, 0)
    let shared = WorkspaceRecordingUpdate(recording: new, owners: [a.id, b.id])
    store.updateRecordings([base, shared])
    XCTAssertEqual(store.inboxEntries.count, 1)
    XCTAssertEqual(store.unread, 0)
    let owner = try XCTUnwrap(store.inboxEntries.first?.owner)
    store.archive(owner)
    XCTAssertTrue(store.inboxEntries.first?.owner !== owner)
    let active = try XCTUnwrap(store.inboxEntries.first?.owner)
    active.recordingSource = .init(list: { _ in [new] })
    store.openEntry(row.id, discuss: true)
    XCTAssertEqual(store.m.uid, active.uid)
    XCTAssertEqual(store.m.threads[store.m.current].attachments.first?.recordingID, new.id)
    store.updateRecordings([base])
    XCTAssertTrue(store.inboxEntries.isEmpty)
    store.updateRecordings([WorkspaceRecordingUpdate(recording: new, owners: [owner.uid])])
    XCTAssertTrue(store.inboxEntries.isEmpty)
    XCTAssertTrue(store.persist())
    let restored = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { restored.pending?.cancel() }
    restored.updateRecordings([base, ready])
    XCTAssertEqual(restored.inboxEntries.count, 1)
    XCTAssertEqual(restored.unread, 0)
  }

  @MainActor func testFolderRecoveryRemovesNoticeAndVisibilityIsPersistent() async throws {
    let store = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { store.pending?.cancel() }
    let path = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    store.m.folders = [LinkFolder(url: path)]
    await store.refreshFolders()
    XCTAssertEqual(store.m.folders.first?.problem, .unavailable)
    XCTAssertEqual(store.unread, 1)
    store.m.folders[0].paused = true
    XCTAssertEqual(store.unread, 0)
    store.m.folders[0].paused = false
    store.readAll()
    XCTAssertEqual(store.inboxEntries.count, 1)
    XCTAssertEqual(store.unread, 0)
    store.inboxSettings.folders = false
    XCTAssertTrue(store.inboxEntries.isEmpty)
    XCTAssertTrue(store.persist())
    let restored = Library(location: url, catalog: WorkspaceCatalog { _ in [] })
    defer { restored.pending?.cancel() }
    XCTAssertFalse(restored.inboxSettings.folders)
    restored.inboxSettings.folders = true
    XCTAssertEqual(restored.inboxEntries.count, 1)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    await restored.refreshFolders()
    XCTAssertNil(restored.m.folders.first?.problem)
    XCTAssertTrue(restored.inboxSettings.read.isEmpty)
    XCTAssertTrue(restored.inboxEntries.isEmpty)
  }
}
