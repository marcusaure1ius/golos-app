import XCTest
@testable import WorkspaceKit

private actor Imports {
  var files = [String]()
  func read(_ path: URL) throws -> String {
    files.append(path.lastPathComponent)
    return try String(contentsOf: path, encoding: .utf8)
  }
}

@MainActor
final class FolderRefreshTests: XCTestCase {
  private func makeFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  func testFreshFilesInBackgroundProjectUseLocalReaderAndRespectPauseExclusionsAndArchive() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let log = Imports()
    let db = Library(location: root.appendingPathComponent("state.local"))
    let other = Model.empty(name: "План")
    db.projects.append(other)
    other.folders = [LinkFolder(url: root)]
    other.knowledge = WorkspaceKnowledge(read: { _, _ in XCTFail(); return [] },
      lookup: { _, _ in XCTFail(); return .init(entries: []) }, extract: { _ in XCTFail(); return [] },
      folderText: { try await log.read($0) }, enqueue: { _, _ in XCTFail("Must stay local") })
    let image = root.appendingPathComponent("notes.png")
    let title = root.appendingPathComponent("source.docx")
    try "Старт".write(to: title, atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.docx"), withDestinationURL: title)
    await db.refreshFolders()
    let revision = try XCTUnwrap(other.docs.first?.revision)
    XCTAssertEqual(other.docs.map(\.url), [title])
    XCTAssertTrue(db.m.docs.isEmpty)
    await db.refreshFolders()
    let first = await log.files
    XCTAssertEqual(first, ["source.docx"])
    other.folders[0].paused = true
    try "Новый".write(to: image, atomically: true, encoding: .utf8)
    await db.refreshFolders()
    XCTAssertEqual(other.docs.map(\.url), [title])
    other.folders[0].paused = false
    await db.refreshFolders()
    XCTAssertEqual(other.docs.count, 2)
    await other.refresh(force: root)
    XCTAssertEqual(other.docs.first(where: { $0.url == title })?.revision, revision)
    other.exclude(image)
    try "Другая версия".write(to: title, atomically: true, encoding: .utf8)
    await db.refreshFolders()
    XCTAssertEqual(other.docs.map(\.text), ["Другая версия"])
    XCTAssertNotEqual(other.docs[0].revision, revision)
    db.archived.append(db.projects.removeLast())
    try "Пауза".write(to: title, atomically: true, encoding: .utf8)
    await db.refreshFolders()
    XCTAssertEqual(other.docs.map(\.text), ["Другая версия"])
  }

  func testArchiveDuringExtractionPreventsCommitAndStopsOtherFolders() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = ControlledReader()
    let log = Imports()
    let db = Library(location: root.appendingPathComponent("state.local"))
    let other = Model.empty(name: "Скрытый проект")
    db.projects.append(other)
    for name in ["one", "two"] {
      let folder = root.appendingPathComponent(name, isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try "Сведения".write(to: folder.appendingPathComponent(name + ".md"), atomically: true, encoding: .utf8)
      other.folders.append(LinkFolder(url: folder))
    }
    other.knowledge = WorkspaceKnowledge(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
      extract: { _ in [] }, folderText: { url in
        let text = try await log.read(url)
        if url.lastPathComponent == "one.md" { await reader.read() }
        return text
      }, enqueue: { _, _ in })
    let job = Task { await db.refreshFolders() }
    try await reader.waitForRead()
    db.archive(other)
    await reader.finish()
    await job.value
    XCTAssertTrue(other.docs.isEmpty)
    let files = await log.files
    XCTAssertEqual(files, ["one.md"])
    db.pending?.cancel()
  }

  func testClosingTheWindowKeepsFolderUpdatesForQuickQuestionsButQuittingStopsThem() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("Workspace.json")
    let folder = root.appendingPathComponent("Отчёты", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let gate = WorkspaceLifetime(refreshInterval: .milliseconds(20))
    let db = gate.open(at: url) { Library(location: url) }
    db.create("План", "")
    db.quick = QuickController(library: db)
    db.m.folders = [LinkFolder(url: folder)]
    gate.close(db)
    let doc = folder.appendingPathComponent("Приёмка.md")
    try "Корпус номер 37".write(to: doc, atomically: true, encoding: .utf8)
    try await wait { db.m.docs.first?.text == "Корпус номер 37" }
    let quick = try XCTUnwrap(gate.quickWhenHidden)
    XCTAssertTrue(quick.library.m.docs.contains { $0.matches("номер 37") })
    XCTAssertEqual(db.m.folders.first?.summary, "1 файл · Проверяю каждые 10 секунд")
    let same = gate.open(at: url) { XCTFail("Lost the menu session"); return Library(location: url) }
    XCTAssertTrue(same === db)
    try FileManager.default.removeItem(at: doc)
    try await wait { db.m.docs.isEmpty }
    gate.close(same)
    XCTAssertTrue(gate.mayQuit { _ in XCTFail(); return false })
    try "Не читать".write(to: doc, atomically: true, encoding: .utf8)
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertTrue(db.m.docs.isEmpty)
    XCTAssertTrue(Library(location: url).m.docs.isEmpty)
  }

  private func wait(for condition: @MainActor () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(3))
    while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition())
  }

  func testAtomicReplacementWithOriginalSizeAndDateInvalidatesTheOldCitation() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("итог.txt")
    let timestamp = Date(timeIntervalSince1970: 1_746_000_000)
    let project = Model.empty(name: "План")
    project.folders = [LinkFolder(url: root)]
    func replace(_ value: String) throws {
      try value.write(to: path, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: path.path)
    }
    try replace("Итог 4100")
    await project.refresh()
    let first = try XCTUnwrap(project.docs.first)
    let oldLink = Attachment(first)
    try replace("Итог 5200")
    await project.refresh()
    let latest = try XCTUnwrap(project.docs.first)
    XCTAssertEqual(first.bytes, latest.bytes)
    XCTAssertEqual(first.modified, latest.modified)
    XCTAssertEqual(latest.text, "Итог 5200")
    XCTAssertNotEqual(latest.revision, first.revision)
    XCTAssertFalse(oldLink.refers(to: latest))
  }

  func testPauseFromOpenMenuSurvivesBackgroundScanAndKeepsTheNewPaths() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = Model.empty(name: "Атлас")
    model.folders = [LinkFolder(url: root)]
    await model.refresh()
    let menu = try XCTUnwrap(model.folders.first)
    let path = root.appendingPathComponent("Аванс.txt")
    try "6900".write(to: path, atomically: true, encoding: .utf8)
    await model.refresh()
    XCTAssertNotEqual(model.folders.first, menu)
    model.setFolder(menu.id, paused: !menu.paused)
    try "5100".write(to: path, atomically: true, encoding: .utf8)
    await model.refresh()
    XCTAssertEqual(model.folders.first?.paths, [path])
    XCTAssertEqual(model.folders.first?.paused, true)
    XCTAssertEqual(model.docs.first?.text, "6900")
    model.setFolder(menu.id, paused: false)
    try await wait { model.docs.first?.text == "5100" }
    model.folders = []
    model.setFolder(menu.id, paused: true)
    XCTAssertTrue(model.folders.isEmpty)
  }

  func testSearchQuotesTheMatchedLineAndOpensInItsProjectWithoutReadingADifferentVersion() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(location: root.appendingPathComponent("state.local"))
    db.create("Атлас", "")
    defer { db.pending?.cancel() }
    let body = String(repeating: "Справка 🧾\n", count: 240) + "Заявка [**Сумма**] превышает лимит 6915 ₽.\nКонец."
    let id = db.m.uid
    let path = root.appendingPathComponent("Аванс.txt")
    db.m.docs = [LocalDoc(url: path, text: body, status: "В индексе")]
    db.create("Берег", "")
    let row = try XCTUnwrap(db.materials(includeFiles: true).first { $0.includes("ЛИМИТ 6915", after: nil) })
    let sample = try XCTUnwrap(row.excerpt("лимит 6915"))
    XCTAssertTrue(sample.leading.contains("[**Сумма**]"))
    XCTAssertEqual(sample.match, "лимит 6915")
    XCTAssertLessThan(sample.leading.count, 50)
    XCTAssertNil(row.excerpt("  "))
    row.show(matching: "ЛИМИТ 6915")
    XCTAssertEqual(db.m.uid, id)
    XCTAssertEqual(db.m.previewLink?.segmentKey, "text#240")
    XCTAssertTrue(db.m.previewLink?.refers(to: db.m.docs[0]) == true)
    db.m.docs[0].text = "Новый текст 8355"
    db.m.previewLink = nil
    row.show(matching: "лимит 6915")
    XCTAssertNil(db.m.previewLink)
    XCTAssertTrue(db.m.warning.contains("изменился"))
  }

  func testOpeningAnIndexedFileKeepsSearchUntilUserChoosesDiscussAndChecksTheRevision() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(location: root.appendingPathComponent("state.local"))
    db.create("Атлас", "")
    defer { db.pending?.cancel() }
    let file = LocalDoc(url: root.appending(path: "Квитанция.txt"), text: "Заказ 8173", status: "В индексе")
    let atlas = db.m
    atlas.docs = [file]
    db.create("Берег", "")
    let shore = db.m
    shore.docs = [file]
    atlas.linked = true
    shore.linked = true
    shore.browse(.sources)
    let list = shore.materialNavigation
    list.documentQuery = "8173"
    let item = try XCTUnwrap(db.materials(includeFiles: true, ownerID: atlas.uid).first)
    list.localSourceID = item.id
    XCTAssertNil(item.id.file(in: shore))
    XCTAssertEqual(item.id.file(in: atlas)?.url, file.url)
    XCTAssertTrue(db.m === shore)
    XCTAssertEqual(shore.material, .sources)
    list.localSourceID = nil
    XCTAssertEqual(list.documentQuery, "8173")
    XCTAssertNil(shore.preview)
    list.localSourceID = item.id
    list.documentID = UUID()
    XCTAssertNil(list.localSourceID)
    let actions = SourceActions(library: db, projectID: nil)
    XCTAssertEqual(actions.destinations(for: .localFile(item.id)).map(\.uid), [atlas.uid])
    atlas.docs[0].text = "Заказ 9284"
    actions.run(.localFile(item.id), project: atlas.uid)
    XCTAssertTrue(db.m === shore)
    XCTAssertTrue(atlas.threads[atlas.current].attachments.isEmpty)
    let updated = try XCTUnwrap(db.materials(includeFiles: true, ownerID: atlas.uid).first)
    actions.run(.localFile(updated.id), project: atlas.uid)
    XCTAssertTrue(db.m === atlas)
    XCTAssertTrue(atlas.threads[atlas.current].attachments.first?.refers(to: atlas.docs[0]) == true)
  }

  func testSourceViewerMarksAPhraseAcrossTwoLongSectionsWithNoRepeatedText() throws {
    let phrase = "синего треугольника"
    let text = String(repeating: "Строка проверки\n", count: 530) + "Правило " + phrase + ".\n"
      + String(repeating: "Дополнение\n", count: 85)
    let result = PassageLayout(text, key: nil, phrase: phrase.uppercased())
    let index = try XCTUnwrap(result.selected)
    XCTAssertEqual(result.blocks[index].text, "Правило синего треугольника.")
    XCTAssertEqual(result.blocks.map(\.text).joined(), text)
    XCTAssertNil(PassageLayout(text, key: nil, phrase: "Такого нет").selected)
  }

  func testSearchPrefersAWholePhraseWhenAnIndexedLineHasOverlappingWindows() {
    let text = String(repeating: "р", count: 1094) + "янтарный сигнал" + String(repeating: "а", count: 1050)
    XCTAssertEqual(SourceExcerpt.passage(text, matching: "ЯНТАРНЫЙ сигнал"), "text#1")
    XCTAssertNil(SourceExcerpt.passage(text, matching: "синий сигнал"))
    XCTAssertNil(SourceExcerpt.passage(text, matching: ""))
    XCTAssertEqual(SourceExcerpt("Всё готово", matching: "все")?.match, "Всё")
  }

  func testDirectDropAndFolderAttachmentExcludeWorkspaceAndHardLinksButNotOtherJSON() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appendingPathComponent("Workspace.json")
    let db = Library(location: workspace)
    db.create("Атлас", "")
    let model = db.m
    let attachment = root.appendingPathComponent("Заказ.json")
    try #"{"заказ":"Панно"}"#.write(to: attachment, atomically: true, encoding: .utf8)
    XCTAssertTrue(db.persist())
    let alias = root.appendingPathComponent("данные.txt")
    try FileManager.default.linkItem(at: workspace, to: alias)
    let symbolic = root.appendingPathComponent("ссылка.json")
    try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: workspace)
    var imported = [URL]()
    model.linked = true
    model.knowledge = WorkspaceKnowledge(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
      extract: { _ in XCTFail("Do not read the snapshot"); return [] },
      enqueue: { _, files in imported += files })
    model.receive([root], index: false)
    try await wait { !model.importing }
    XCTAssertEqual(model.threads[model.current].attachments.compactMap { $0.url?.resolvingSymlinksInPath() },
                   [attachment.resolvingSymlinksInPath()])
    model.receive([workspace, alias, symbolic, attachment], index: true)
    try await wait { !model.importing }
    XCTAssertEqual(imported, [attachment])
    model.receive([workspace], index: false)
    try await wait { !model.importing }
    XCTAssertEqual(model.threads[model.current].attachments.compactMap { $0.url?.resolvingSymlinksInPath() },
                   [attachment.resolvingSymlinksInPath()])
    XCTAssertFalse(model.warning.isEmpty)
    db.pending?.cancel()
  }

  func testHistoryReplacesTheSecondFileWhileTheFirstIsStillInOCR() async throws {
    for watching in [true, false] {
      let root = try makeFolder()
      defer { try? FileManager.default.removeItem(at: root) }
      let history = root.appendingPathComponent("Workspace.json")
      let files = root.appendingPathComponent("Условия", isDirectory: true)
      try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
      let first = files.appendingPathComponent("a.txt")
      let second = files.appendingPathComponent("b.txt")
      for file in [first, second] {
        try "Материалы".write(to: file, atomically: true, encoding: .utf8)
      }
      let db = Library(location: history)
      db.create("Атлас", "")
      let model = db.m
      let gate = ControlledReader()
      let log = Imports()
      model.linked = false
      model.knowledge = WorkspaceKnowledge(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
        extract: { _ in [] }, folderText: { file in
          if file.lastPathComponent == "a.txt" { await gate.read() }
          return try await log.read(file)
        }, enqueue: { _, _ in XCTFail("Local files only") })
      XCTAssertTrue(db.persist())
      db.pending?.cancel()
      // Creating the link changes the history inode's ctime. Observe the scan
      // itself, before the independent stale-writer guard can reject a commit.
      let job = Task { () -> FolderScan? in
        if watching {
          return await FolderScan(LinkFolder(url: files), [], reader: model.knowledge?.folderText,
                                  force: false, workspaceFile: history)
        }
        model.receive([first, second], index: true)
        return nil
      }
      try await gate.waitForRead()
      do {
        try FileManager.default.removeItem(at: second)
        try FileManager.default.linkItem(at: history, to: second)
      } catch {
        await gate.finish()
        throw error
      }
      await gate.finish()
      let scan = await job.value
      try await wait { !model.importing && !model.scanning }
      let reads = await log.files
      XCTAssertEqual(reads, ["a.txt"])
      XCTAssertEqual((scan?.changed ?? model.docs).map(\.url), [first])
      if watching { XCTAssertEqual(scan?.link.paths, [first]) }
      db.pending?.cancel()
    }
  }

  func testPreviousWorkspaceLocationsArePrivateEvenAfterMigration() throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let active = root.appending(path: "Golos Workspace/Workspace.json")
    let external = root.appending(path: "Workspace.json")
    try "Обычный документ".write(to: external, atomically: true, encoding: .utf8)
    for name in ["Golos Meet Focus 07", "Golos Meet Focus"] {
      let old = root.appending(path: name + "/Workspace.json")
      try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
      try "Архив".write(to: old, atomically: true, encoding: .utf8)
      let alias = root.appendingPathComponent(name + ".txt")
      try FileManager.default.linkItem(at: old, to: alias)
      let handle = try FileHandle(forReadingFrom: alias)
      defer { try? handle.close() }
      XCTAssertTrue(WorkspaceStorage.isHistory(old, at: active))
      XCTAssertTrue(WorkspaceStorage.isHistory(alias, at: active))
      XCTAssertTrue(WorkspaceStorage.isHistory(external, at: active, opened: handle))
      XCTAssertFalse(WorkspaceStorage.isHistory(external, at: active))
    }
  }

  func testTheWorkspaceCannotBecomeItsOwnFolderSource() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(location: root.appendingPathComponent("Workspace.json"))
    db.create("План", "")
    let realDoc = root.appendingPathComponent("Карточка.json")
    try #"{"note":"Синяя партия"}"#.write(to: realDoc, atomically: true, encoding: .utf8)
    db.m.folders = [LinkFolder(url: root)]
    XCTAssertTrue(db.persist())
    for _ in 0..<2 {
      await db.refreshFolders()
      XCTAssertTrue(db.persist())
    }
    XCTAssertEqual(db.m.docs.map(\.url), [realDoc])
    XCTAssertEqual(db.m.folders.first?.paths, [realDoc])
    db.pending?.cancel()
  }

  func testCappedFolderKeepsExactPriorMembersAndReplacesARemovedFile() async throws {
    let root = try makeFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    for n in 0..<54 {
      try "Текст \(n)".write(to: root.appendingPathComponent("\(n).txt"), atomically: true, encoding: .utf8)
    }
    let m = Model.empty(name: "План")
    m.folders = [LinkFolder(url: root)]
    await m.refresh()
    let preview = Set(m.docs.map(\.url))
    XCTAssertEqual(preview.count, 50)
    XCTAssertTrue(m.folders[0].status.contains("50"))
    XCTAssertTrue(m.folders[0].summary.contains("50"))
    try "Важное".write(to: root.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
    await m.refresh()
    XCTAssertEqual(Set(m.docs.map(\.url)), preview)
    let removed = try XCTUnwrap(preview.first)
    try FileManager.default.removeItem(at: removed)
    await m.refresh()
    let updated = Set(m.docs.map(\.url))
    XCTAssertEqual(updated.count, 50)
    XCTAssertFalse(updated.contains(removed))
    XCTAssertEqual(preview.intersection(updated).count, 49)
  }
}
