import XCTest
@testable import WorkspaceKit

/// Each Library represents an app window/process with its own pending saves.
/// Use independent snapshots and check the recovered workflow, not raw keys.
final class WorkspaceDurabilityTests: XCTestCase {
  @MainActor func testImplicitWorkspaceNeverLoadsOrSavesAnyProfile() async throws {
    if let home = ProcessInfo.processInfo.environment["GOLOS_TEST_HOME"] {
      let support = URL(fileURLWithPath: home).appending(path: "Library/Application Support")
      XCTAssertEqual(URL.applicationSupportDirectory.resolvingSymlinksInPath().path,
                     support.resolvingSymlinksInPath().path)
    }
    let first = Library()
    defer { first.pending?.cancel() }
    // Stop before mutating anything if a regression bound a real file.
    guard first.url == nil else { return XCTFail("An implicit workspace opened a disk profile") }
    let original = first.m.uid
    first.create("Локальная проверка", "")
    first.m.threads[0].draft = "Черновик только в памяти"
    XCTAssertNil(first.pending)
    XCTAssertTrue(first.persist())
    XCTAssertTrue(first.safeToRelease())
    let second = Library(location: nil)
    defer { second.pending?.cancel() }
    XCTAssertNil(second.url)
    XCTAssertFalse(second.projects.contains { $0.uid == original || $0.name == "Локальная проверка" })
    XCTAssertTrue(second.projects.allSatisfy { $0.threads.allSatisfy { $0.draft != "Черновик только в памяти" } })
  }

  @MainActor func testMenuBarCanKeepWritingWithWindowClosedWithoutOpeningAStaleProject() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let gate = WorkspaceLifetime()
    let library = gate.open(at: file) { Library(location: file) }
    library.create("Чат", "")
    library.quick = QuickController(library: library)
    library.m.threads[0].draft = "Мой текст"
    gate.close(library)
    let panel = try XCTUnwrap(gate.quickWhenHidden)
    panel.input = "Короткий вопрос"
    let reopened = gate.open(at: file) { XCTFail("Quick edits must be visible in the active session"); return Library(location: file) }
    XCTAssertTrue(reopened === library)
    XCTAssertEqual(reopened.m.quickDraft, "Короткий вопрос")
    XCTAssertEqual(reopened.m.threads[0].draft, "Мой текст")
    gate.close(reopened)
    let other = Library(location: file)
    XCTAssertEqual(other.m.quickDraft, "Короткий вопрос")
    other.m.threads[0].draft = "Другое окно"
    XCTAssertTrue(other.persist())
    XCTAssertNil(gate.quickWhenHidden)
    let fresh = gate.open(at: file) { Library(location: file) }
    XCTAssertFalse(reopened === fresh)
    XCTAssertEqual(fresh.m.threads[0].draft, "Другое окно")
    XCTAssertTrue(gate.mayQuit { _ in XCTFail(); return false })
  }

  @MainActor func testQuitCommitsTheLastEditBeforeAutosaveCanRun() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let gate = WorkspaceLifetime()
    let window = gate.open(at: file) { Library(location: file) }
    window.create("Берег", "")
    window.create("Атлас", "")
    let id = window.m.uid
    window.m.threads[0].draft = "Черновик перед выходом"
    window.schedule()
    // No actor suspension between the edit and the quit decision. Even on
    // a slow machine the pending save cannot complete before this assertion.
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "")
    XCTAssertTrue(gate.mayQuit { _ in XCTFail("Uncontested write failed"); return false })
    let reopened = Library(location: file)
    XCTAssertEqual(reopened.m.uid, id)
    XCTAssertEqual(reopened.m.threads[0].draft, "Черновик перед выходом")
    XCTAssertEqual(reopened.projects.first { $0.name == "Берег" }?.threads[0].draft, "")
  }

  @MainActor func testImmediateQuitStopsOnConflictEvenBeforeDeferredSave() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let writer = Library(location: file)
    writer.create("Текст", "")
    let gate = WorkspaceLifetime()
    let window = gate.open(at: file) { Library(location: file) }
    writer.m.threads[0].draft = "Второе окно"
    XCTAssertTrue(writer.persist())
    window.m.threads[0].draft = "Первое окно"
    window.schedule()
    XCTAssertFalse(gate.mayQuit { item in
      XCTAssertTrue(item.externalChange)
      XCTAssertEqual(item.m.threads[0].draft, "Первое окно")
      return false
    })
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "Второе окно")
    let recovery = root.appending(path: "Копия.json")
    try window.exportUnsaved(to: recovery)
    XCTAssertTrue(window.safeToRelease())
    window.m.threads[0].draft += " — уточнение"
    window.schedule()
    XCTAssertFalse(gate.mayQuit { _ in false })
    XCTAssertEqual(Library(location: recovery).m.threads[0].draft, "Первое окно")
    let second = root.appending(path: "Уточнение.json")
    try window.exportUnsaved(to: second)
    XCTAssertTrue(gate.mayQuit { _ in XCTFail("A current export needs no more prompts"); return false })
    XCTAssertEqual(Library(location: second).m.threads[0].draft, "Первое окно — уточнение")
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "Второе окно")
  }

  @MainActor func testClosingAndReopeningBeforeQuitKeepsUnsavedEditsInSameProfileOnly() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let writer = Library(location: file)
    writer.create("Черновик", "")
    let gate = WorkspaceLifetime()
    weak var retained: Library?
    do {
      let window = gate.open(at: file) { Library(location: file) }
      retained = window
      writer.m.threads[0].draft = "Версия на диске"
      XCTAssertTrue(writer.persist())
      window.m.threads[0].draft = "Только в памяти"
      gate.close(window)
    }
    XCTAssertNotNil(retained)
    let anotherProfile = root.appending(path: "Another.json")
    let another = gate.open(at: anotherProfile) { Library(location: anotherProfile) }
    XCTAssertFalse(another === retained)
    XCTAssertFalse(another.projects.contains { $0.name == "Черновик" })
    gate.close(another)
    XCTAssertFalse(gate.mayQuit { _ in false })
    let restored = gate.open(at: file) { XCTFail("Dropped a recoverable edit"); return Library(location: file) }
    XCTAssertTrue(restored === retained)
    XCTAssertEqual(restored.m.threads[0].draft, "Только в памяти")
    try restored.exportUnsaved(to: root.appending(path: "Сохранено.json"))
    gate.close(restored)
    let clean = gate.open(at: file) { Library(location: file) }
    XCTAssertFalse(clean === restored)
    XCTAssertEqual(clean.m.threads[0].draft, "Версия на диске")
    XCTAssertTrue(gate.mayQuit { _ in XCTFail(); return false })
  }

  @MainActor func testAnUneditedStaleWindowCanCloseButEditingAfterCorruptLoadIsProtected() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let original = Library(location: file)
    original.create("Черновик", "")
    let window = Library(location: file)
    let invalid = Data("Чужая версия".utf8)
    try invalid.write(to: file, options: .atomic)
    XCTAssertTrue(window.safeToRelease())
    let blocked = Library(location: file)
    XCTAssertTrue(blocked.blocked)
    XCTAssertTrue(blocked.safeToRelease())
    blocked.m.threads[0].draft = "Новый текст"
    XCTAssertFalse(blocked.safeToRelease())
    let copy = root.appending(path: "Копия.json")
    try blocked.exportUnsaved(to: copy)
    XCTAssertTrue(blocked.safeToRelease())
    XCTAssertEqual(Library(location: copy).m.threads[0].draft, "Новый текст")
    XCTAssertEqual(try Data(contentsOf: file), invalid)
  }

  @MainActor func testOpeningAndClosingWithoutChangesDoesNotInvalidateAnotherWindow() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let author = Library(location: file)
    author.create("Редактура", "")
    XCTAssertTrue(author.persist())
    let before = try WorkspaceFile.read(at: file).1
    let observer = Library(location: file)
    XCTAssertTrue(observer.persist())
    XCTAssertEqual(try WorkspaceFile.read(at: file).1, before)
    author.m.threads[0].draft = "Следующая правка"
    XCTAssertTrue(author.persist())
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "Следующая правка")
  }

  @MainActor func testFirstWriterMustOwnSharedLockBeforePublishing() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(path: "Workspace.json")
    let lock = open(root.appending(path: ".Workspace.json.lock").path, O_RDWR | O_CREAT, 0o600)
    XCTAssertGreaterThanOrEqual(lock, 0)
    defer { close(lock) }
    XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
    let first = Library(location: file)
    XCTAssertFalse(first.persist())
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(flock(lock, LOCK_UN), 0)
    let next = Library(location: file)
    next.m.threads[0].draft = "Победившая версия"
    XCTAssertTrue(next.persist())
    XCTAssertFalse(first.persist())
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "Победившая версия")
  }

  @MainActor func testReopeningWhileSQLiteStillContainsProjectCannotCancelDeletion() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let project = WorkspaceProject(id: UUID(), name: "Для удаления")
    var interrupted: Library?
    let catalog = WorkspaceCatalog { change in
      XCTAssertEqual(change, .remove(project.id))
      let other = Library(location: file, catalog: .init { _ in XCTFail("Unexpected change"); return [] })
      interrupted = other
      XCTAssertEqual(other.pendingDeletion, project.id)
      other.synchronize([project])
      XCTAssertEqual(Library(location: file).pendingDeletion, project.id)
      other.m.threads[0].draft = "Не возвращать удалённый проект"
      XCTAssertFalse(other.persist())
      return []
    }
    let writer = Library(location: file, catalog: catalog)
    writer.synchronize([project])
    writer.m.threads[0].draft = "Приватная заметка"
    XCTAssertTrue(writer.persist())
    await writer.deleteProject(writer.m)
    XCTAssertNotNil(interrupted)
    XCTAssertFalse(writer.blocked)
    let after = Library(location: file, catalog: catalog)
    after.synchronize([])
    XCTAssertNil(after.pendingDeletion)
    XCTAssertFalse(after.projects.contains { $0.uid == project.id })
  }

  @MainActor func testClosingAnOlderCopyCannotDiscardLaterEdits() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let first = Library(location: file)
    first.create("Тестовая версия", "")
    XCTAssertTrue(first.persist())
    let later = Library(location: file)
    later.m.threads[0].draft = "Не потерять новый черновик"
    XCTAssertTrue(later.persist())
    first.m.threads[0].draft = "Устаревшая копия"
    XCTAssertFalse(first.persist())
    XCTAssertFalse(first.saveError.isEmpty)
    let after = Library(location: file)
    XCTAssertEqual(after.m.threads[0].draft, "Не потерять новый черновик")
    XCTAssertEqual(first.m.threads[0].draft, "Устаревшая копия")
    let copy = root.appending(path: "Резерв.json")
    try first.exportUnsaved(to: copy)
    XCTAssertThrowsError(try first.exportUnsaved(to: copy))
    XCTAssertThrowsError(try first.exportUnsaved(to: file))
    XCTAssertEqual(Library(location: copy).m.threads[0].draft, "Устаревшая копия")
    XCTAssertEqual(Library(location: file).m.threads[0].draft, "Не потерять новый черновик")
    XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }

  @MainActor func testOldWindowCannotUndoProjectDeletionOrRecreateMissingFile() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let original = Library(location: file)
    original.create("Проект", "")
    let deleted = original.m.uid
    let next = Library(location: file)
    next.remove(next.m)
    XCTAssertTrue(next.persist())
    XCTAssertFalse(original.persist())
    XCTAssertFalse(Library(location: file).projects.contains { $0.uid == deleted })
    try FileManager.default.removeItem(at: file)
    XCTAssertFalse(next.persist())
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  @MainActor func testConflictStopsBothCatalogChangesAndLateFirstSaves() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let catalog = WorkspaceCatalog { _ in XCTFail("A stale window changed project ownership"); return [] }
    let stale = Library(location: file, catalog: catalog)
    stale.synchronize([])
    let first = Library(location: file)
    first.create("Проект нового окна", "")
    let result = await stale.saveProject("Запоздавшая правка", "")
    XCTAssertNil(result)
    XCTAssertTrue(stale.blocked)
    XCTAssertFalse(stale.persist())
    XCTAssertEqual(Library(location: file).m.name, "Проект нового окна")
  }

  @MainActor func testInPlaceChangesAndIdenticalSizeReplacementsInvalidateTheSnapshot() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let first = Library(location: file)
    first.create("АБВГ", "")
    let original = try String(contentsOf: file, encoding: .utf8)
    let updated = original.replacingOccurrences(of: "АБВГ", with: "ДЕЖЗ")
    XCTAssertNotEqual(original, updated)
    let handle = try FileHandle(forWritingTo: file)
    try handle.write(contentsOf: Data(updated.utf8))
    try handle.close()
    XCTAssertFalse(first.persist())
    let current = Library(location: file)
    XCTAssertEqual(current.m.name, "ДЕЖЗ")
    try Data(original.utf8).write(to: file, options: .atomic)
    XCTAssertFalse(current.persist())
    XCTAssertEqual(Library(location: file).m.name, "АБВГ")
  }

  @MainActor func testWorkspaceChangedToUnreadableBytesIsNeverOverwritten() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let first = Library(location: file)
    XCTAssertTrue(first.persist())
    let replacement = Data("Отложенное восстановление".utf8)
    try replacement.write(to: file, options: .atomic)
    first.m.threads[0].draft = "Проверка"
    XCTAssertFalse(first.persist())
    XCTAssertEqual(try Data(contentsOf: file), replacement)
  }

  @MainActor func testAnUnrelatedWorkspaceCannotBeReadThroughALink() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Workspace.json")
    let linked = root.appending(path: "Alias.json")
    let original = Library(location: file)
    original.create("Другой профиль", "")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: file)
    let other = Library(location: linked)
    XCTAssertTrue(other.blocked)
    XCTAssertFalse(other.projects.contains { $0.name == "Другой профиль" })
    XCTAssertFalse(other.persist())
    XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: linked.path))
  }
}
