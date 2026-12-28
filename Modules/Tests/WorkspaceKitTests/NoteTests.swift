import XCTest
@testable import WorkspaceKit

private actor NoteLog {
  var entries: [String] = []
  func save(_ value: String) { entries.append(value) }
}

@MainActor
final class NoteTests: XCTestCase {
  private let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Условия", filename: "Условия.txt")
  private let first = WorkspacePassage(id: "p1", location: "стр. 1", text: "Сорок")
  private let second = WorkspacePassage(id: "p2", location: "стр. 2", text: "Сто")
  private let meeting = WorkspaceRecording(id: "m", name: "Старт", date: .now)

  private func model(log: NoteLog = NoteLog()) -> Model {
    let m = Model.empty(name: "Берег")
    let owner = m.uid
    m.linked = true
    m.availableDocuments = [file]
    m.recordingSource = .init(list: { [meeting] _ in [meeting] })
    let memory = WorkspaceMemory(prepare: { id, src in
      guard owner == id, case .document(_, let key) = src else { throw CancellationError() }
      return .init(text: "Источник " + key, location: "Глава 1") { kind, text in
        await log.save([key, kind.rawValue, text].joined(separator: " · "))
        return .saved
      }
    }, read: { _ in .init(current: []) })
    m.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
                        extract: { _ in [] }, memory: memory, enqueue: { _, _ in })
    return m
  }

  func testSplitUtteranceKeepsSelectedChunkAndDraftForEachPart() async throws {
    let m = model()
    let longText = String(repeating: "окно ", count: 300) + "последняя часть"
    let line = WorkspaceLine(time: "1:08", speaker: "А", text: longText, key: "68.0#0")
    m.recordingSource = .init(list: { [meeting] _ in [meeting] }, transcript: { _, _ in [line] })
    let memory = WorkspaceMemory(prepare: { _, source in
      guard case let .recording(_, _, _, fragment) = source else { throw CancellationError() }
      let text = fragment == "b" ? "последняя часть" : "первая часть"
      return .init(text: text, location: "1:08", fragments: fragment == nil ? ["a","b"] : []) { _, _ in .saved }
    }, read: { _ in .init(current: []) })
    m.knowledge = .init(read: { _, _ in [] }, lookup: { _, _ in .init(entries: []) },
                        extract: { _ in [] }, memory: memory, enqueue: { _, _ in })
    let indexed = WorkspaceMatch(source: .recording(id: "m", start: 68),
      passage: .init(id: "b", location: "1:08", text: "последняя часть"), semantic: false)
    let exact = try XCTUnwrap(m.resolve(indexed))
    XCTAssertEqual(exact.recordingFragment, "b")
    XCTAssertEqual(exact.recordingDigest, WorkspaceMemory.lineDigest(longText))
    XCTAssertEqual(m.noteChoices(in: [exact]).first?.source,
                   .recording(id: "m", start: 68, lineDigest: WorkspaceMemory.lineDigest(longText), fragment: "b"))
    m.beginNote([Attachment(meeting, line: line)])
    let note = try XCTUnwrap(m.memoryNote)
    await note.load(in: m)
    XCTAssertEqual(note.choices.count, 2)
    note.text = "моё редактирование"
    note.select(1)
    await note.load(in: m)
    XCTAssertEqual(note.text, "последняя часть")
    note.select(0)
    await note.load(in: m)
    XCTAssertEqual(note.text, "моё редактирование")
  }

  func testOnlyCurrentLocalEvidenceWithPreciseReferencesIsOffered() async throws {
    let m = model()
    let doc = Attachment(file, passage: first)
    var foreign = doc
    foreign.ownerID = UUID()
    let old = WorkspaceDocument(id: file.id, version: UUID(), title: file.title, filename: file.filename)
    let line = Attachment(meeting, line: .init(time: "1:08", speaker: "А", text: "Важно", key: "68.0#1"))
    var unknown = line
    unknown.recordingID = "gone"
    var bad = line
    bad.segmentKey = "nan#1"
    let rejected = [foreign, Attachment(old, passage: first), Attachment(file), .talk("1:08"),
                    Attachment(meeting, stamp: "1:08", key: "68.0#1"), unknown, bad, .init(.tasks)]
    XCTAssertTrue(m.noteChoices(in: rejected).isEmpty)
    let refs = [doc, doc, line, line, Attachment(file, passage: second)]
    let choices = m.noteChoices(in: refs)
    XCTAssertEqual(choices.map(\.source), [
      .document(file, fragment: "p1"),
      .recording(id: "m", start: 68, lineDigest: WorkspaceMemory.lineDigest("Важно")),
      .document(file, fragment: "p2")
    ])
    m.demo = true
    XCTAssertTrue(m.noteChoices(in: refs).isEmpty)
    m.demo = false
    m.linked = false
    XCTAssertTrue(m.noteChoices(in: refs).isEmpty)
  }

  func testChangingSourcePreservesTheRightDraftAndOnlyCommitsOnce() async throws {
    let log = NoteLog()
    let m = model(log: log)
    m.beginNote([Attachment(file, passage: first), Attachment(file, passage: second)])
    let note = try XCTUnwrap(m.memoryNote)
    XCTAssertTrue(m.modal)
    XCTAssertFalse(note.canSave)
    await note.load(in: m)
    XCTAssertEqual(note.text, "Источник p1")
    note.text = "   "
    XCTAssertFalse(note.canSave)
    note.text = String(repeating: "о", count: 4001)
    XCTAssertFalse(note.canSave)
    note.text = "  Моя заметка  "
    note.kind = .agreement
    note.select(1)
    XCTAssertFalse(note.canSave)
    await note.load(in: m)
    XCTAssertEqual(note.text, "Источник p2")
    note.select(0)
    await note.load(in: m)
    XCTAssertEqual(note.text, "  Моя заметка  ")
    XCTAssertEqual(note.kind, .agreement)
    await note.save(in: m)
    await note.save(in: m)
    let entries = await log.entries
    XCTAssertEqual(entries, ["p1 · agreement · Моя заметка"])
    XCTAssertEqual(note.result, .saved)
    m.dismissModal()
    XCTAssertFalse(m.modal)
  }

  func testProjectDetachedOrModalClosedDuringPreviewPreventsCommit() async throws {
    let log = NoteLog()
    let m = model(log: log)
    let refs = [Attachment(file, passage: first)]
    m.beginNote(refs)
    let original = try XCTUnwrap(m.memoryNote)
    await original.load(in: m)
    m.dismissModal()
    m.beginNote(refs)
    await original.save(in: m)
    let now = try XCTUnwrap(m.memoryNote)
    await now.load(in: m)
    m.linked = false
    await now.save(in: m)
    XCTAssertNil(now.result)
    let entries = await log.entries
    XCTAssertEqual(entries, [])
  }
}
