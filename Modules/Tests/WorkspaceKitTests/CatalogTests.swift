import Foundation
import XCTest
@testable import WorkspaceKit

final class CatalogTests: XCTestCase {
  @MainActor func testAddingFilesPreservesTheVisibleListAndQueryOnBothRoutes() {
    let m = Model.empty(name: "Маршрут")
    for entry in [WorkspaceDestination.project(m.uid), .projectSources(m.uid)] {
      m.browse(entry)
      let visit = m.materialNavigation
      visit.showsDocuments = entry == .project(m.uid) ? true : nil
      visit.documentQuery = "8173"
      visit.documentID = UUID()
      visit.documentVersionID = UUID()
      m.revealProjectSources()
      XCTAssertTrue(m.materialNavigation === visit)
      XCTAssertEqual(m.materialNavigation.documentQuery, "8173")
      XCTAssertNil(m.materialNavigation.documentID)
      XCTAssertNil(m.materialNavigation.documentVersionID)
    }
    m.browse(.projectSources(m.uid), recordingID: "другая встреча")
    m.materialNavigation.showsDocuments = false
    m.revealProjectSources()
    XCTAssertNil(m.materialNavigation.meetingID)
    XCTAssertEqual(m.material, .projectSources(m.uid))
    XCTAssertNotEqual(m.materialNavigation.showsDocuments, false)
    m.browse(.project(UUID()))
    m.materialNavigation.showsDocuments = true
    m.materialNavigation.documentQuery = "из чужого проекта"
    m.revealProjectSources()
    XCTAssertEqual(m.materialNavigation.documentQuery, "")
    XCTAssertEqual(m.material, .projectSources(m.uid))
  }


  @MainActor func testMaterialSelectionSurvivesPreferencesButNeverLeaksToNextVisit() {
    let m = Model.empty(name: "Интервью")
    m.browse(.unassigned, recordingID: "new-recording")
    let visit = m.materialNavigation
    visit.meetingQuery = "цена"
    visit.showsMeetingMemory = true
    visit.memorySection = "История"
    visit.documentID = UUID()
    m.browse(.preferences(.agent))
    XCTAssertTrue(m.settings)
    m.settings = false
    XCTAssertTrue(visit === m.materialNavigation)
    XCTAssertEqual(m.materialNavigation.meetingID, "new-recording")
    XCTAssertEqual(m.materialNavigation.meetingQuery, "цена")
    XCTAssertTrue(m.materialNavigation.showsMeetingMemory)
    XCTAssertEqual(m.materialNavigation.memorySection, "История")
    visit.meetingID = "a-different-recording"
    XCTAssertFalse(visit.showsMeetingMemory)
    XCTAssertNil(visit.memorySection)
    visit.memorySection = "Обзор"
    m.browse(.meetings)
    XCTAssertFalse(visit === m.materialNavigation)
    XCTAssertNil(m.materialNavigation.meetingID)
    XCTAssertNil(m.materialNavigation.documentID)
    XCTAssertNil(m.materialNavigation.memorySection)
    XCTAssertEqual(m.materialNavigation.meetingQuery, "")
  }

  @MainActor func testOneProjectSurvivesMultipleStoresRenameArchiveRestoreAndRestart() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let existing = WorkspaceProject(id: UUID(), name: "Проект с записями")
    var records = [existing]
    var changes = [WorkspaceCatalog.Change]()
    let catalog = WorkspaceCatalog { change in
      changes.append(change)
      switch change {
      case let .create(id, name): records.append(.init(id: id, name: name))
      case let .rename(id, name):
        let i = try XCTUnwrap(records.firstIndex { $0.id == id })
        records[i] = .init(id: id, name: name)
      case let .remove(id): records.removeAll { $0.id == id }
      }
      return records
    }
    let db = Library(location: file, catalog: catalog)
    XCTAssertFalse(db.m.demo)
    db.synchronize(records)
    XCTAssertEqual(db.projects.count, 1)
    XCTAssertEqual(db.m.uid, existing.id)
    XCTAssertTrue(db.m.linked)
    let item = await db.saveProject("  Разработка  ", "Планы")
    let project = try XCTUnwrap(item)
    XCTAssertTrue(db.m === project)
    XCTAssertTrue(project.linked)
    XCTAssertEqual(changes, [.create(project.uid, "Разработка")])
    project.threads[0].draft = "Работа с проектом"
    db.editing = project
    db.creating = true
    _ = await db.saveProject("Эксперимент", "Планы")
    XCTAssertEqual(changes.last, .rename(project.uid, "Эксперимент"))
    db.archive(project)
    db.synchronize(records)
    XCTAssertEqual(db.projects.count, 1)
    XCTAssertEqual(db.archived.count, 1)
    let other = Library(location: file, catalog: catalog)
    other.synchronize(records)
    XCTAssertEqual(other.m.uid, existing.id)
    XCTAssertTrue(other.archived.first?.linked == true)
    other.restoreProject(try XCTUnwrap(other.archived.first))
    XCTAssertEqual(other.m.uid, project.uid)
    XCTAssertEqual(other.m.threads[0].draft, "Работа с проектом")
    XCTAssertEqual(other.m.name, "Эксперимент")
    await other.deleteProject(other.m)
    XCTAssertEqual(changes.last, .remove(project.uid))
    XCTAssertEqual(other.projects.count, 1)
    XCTAssertTrue(other.archived.isEmpty)
    XCTAssertEqual(Library(location: file, catalog: catalog).m.uid, existing.id)
  }

  @MainActor func testRestoringLastArchivedProjectDoesNotMultiplyBlankPlaceholders() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let catalog = WorkspaceCatalog { _ in XCTFail("Restoring must not write to the external catalogue"); return [] }
    let db = Library(location: file, catalog: catalog)
    db.synchronize([])
    db.m.threads[0].draft = "Не потерять"
    let id = db.m.uid
    db.archive(db.m)
    let next = Library(location: file, catalog: catalog)
    next.restoreProject(try XCTUnwrap(next.archived.first))
    XCTAssertEqual(next.projects.count, 1)
    XCTAssertEqual(next.m.uid, id)
    XCTAssertEqual(next.m.threads[0].draft, "Не потерять")
  }

  @MainActor func testDeletionWaitsForKnownOwnershipAndWritableWorkspaceThenRecovers() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let old = Library(location: file)
    old.create("Старый", "")
    old.m.threads[0].draft = "Не терять"
    old.persist()
    let row = WorkspaceProject(id: old.m.uid, name: old.m.name)
    let catalog = WorkspaceCatalog { _ in XCTFail("Attempted to change SQLite before durable intent"); return [] }
    let db = Library(location: file, catalog: catalog)
    db.catalogueUnavailable()
    await db.deleteProject(db.m)
    XCTAssertEqual(db.m.uid, row.id)
    db.synchronize([row])
    db.url = file.appendingPathComponent("impossible")
    await db.deleteProject(db.m)
    XCTAssertEqual(db.m.uid, row.id)
    db.url = file
    db.pendingDeletion = row.id
    XCTAssertTrue(db.persist())
    let pending = Library(location: file, catalog: catalog)
    pending.catalogueUnavailable()
    XCTAssertEqual(pending.m.threads[0].draft, "Не терять")
    pending.synchronize([row]) // SQLite had never committed
    XCTAssertEqual(pending.m.uid, row.id)
    XCTAssertNil(pending.pendingDeletion)
    // The recovery window has just cleared the old intent on disk.
    // A stale window may not re-arm it on close. The current writer can.
    db.pendingDeletion = row.id
    XCTAssertFalse(db.persist())
    XCTAssertNil(Library(location: file, catalog: catalog).pendingDeletion)
    pending.pendingDeletion = row.id
    XCTAssertTrue(pending.persist())
    let recovery = Library(location: file, catalog: catalog)
    recovery.synchronize([]) // SQLite had committed
    XCTAssertFalse(recovery.projects.contains { $0.uid == row.id })
    XCTAssertNil(Library(location: file, catalog: catalog).pendingDeletion)
  }

  @MainActor func testSiblingNamesAndPlaceholderDraft() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let db = Library(location: file, catalog: WorkspaceCatalog { _ in [] })
    let parent = UUID()
    db.synchronize([.init(id: UUID(), name: "А / Первый", localName: "Первый", parentID: parent),
                    .init(id: UUID(), name: "А / Второй", localName: "Второй", parentID: parent),
                    .init(id: UUID(), name: "Третий")])
    XCTAssertTrue(db.conflict("первый", except: db.projects[1]))
    XCTAssertFalse(db.conflict("Третий", except: db.projects[1]))
    while db.projects.count > 1 { db.archive(db.m) }
    db.archive(db.m)
    db.m.quickDraft = "Оставить"
    let id = db.m.uid
    db.restoreProject(try XCTUnwrap(db.archived.first))
    XCTAssertEqual(db.projects.first { $0.uid == id }?.quickDraft, "Оставить")
    XCTAssertEqual(Library(location: file).projects.first { $0.uid == id }?.quickDraft, "Оставить")
  }

  @MainActor func testLegacyContactDoesNotCrossNamesAndFailedWriteDoesNotPublish() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Workspace.json")
    let old = Library(location: file)
    old.create("Повтор", "Личный")
    let id = old.m.uid
    var actions = [WorkspaceCatalog.Change]()
    let different = WorkspaceProject(id: UUID(), name: "Повтор")
    let catalog = WorkspaceCatalog { change in
      actions.append(change)
      if case let .create(key, name) = change, key == id { return [different, .init(id: id, name: name)] }
      throw CocoaError(.fileWriteNoPermission)
    }
    let db = Library(location: file, catalog: catalog)
    db.synchronize([different])
    XCTAssertFalse(db.m.linked)
    XCTAssertEqual(db.projects.filter { $0.name == "Повтор" }.count, 2)
    await db.connectIfNeeded(db.m, destination: .project(id))
    XCTAssertTrue(db.m.linked)
    XCTAssertEqual(db.m.uid, id)
    XCTAssertEqual(db.m.material, .project(id))
    db.creating = true
    db.editing = db.m
    let failedEdit = await db.saveProject("Опечатка", "")
    XCTAssertNil(failedEdit)
    XCTAssertTrue(db.creating)
    XCTAssertEqual(db.m.name, "Повтор · " + id.uuidString.prefix(6))
    XCTAssertEqual(db.m.about, "Личный")
    db.creating = false
    await db.deleteProject(db.m)
    XCTAssertEqual(db.m.uid, id)
    XCTAssertFalse(db.m.warning.isEmpty)
    db.synchronize([different])
    await db.connectIfNeeded(db.m, destination: .project(id))
    XCTAssertEqual(actions, [.create(id, "Повтор · " + id.uuidString.prefix(6)), .rename(id, "Опечатка"), .remove(id)])
    XCTAssertFalse(db.m.linked)
    let failedCreate = await db.saveProject("Новый", "")
    XCTAssertNil(failedCreate)
    XCTAssertEqual(db.projects.count, 3)
    XCTAssertFalse(db.busy)
  }
}
