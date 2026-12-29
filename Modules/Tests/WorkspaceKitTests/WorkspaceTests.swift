import AppKit
import XCTest
@testable import WorkspaceKit
final class WorkspaceTests: XCTestCase {
    @MainActor func testInlineVoiceShowsTheMatchingRecoveryPage() {
        let voice = Voice()
        let model = Model()
        for (reason, page) in [
            ("Выбери доступный микрофон в настройках «Голоса».", PreferencePage.microphone),
            ("Микрофон недоступен. Проверь устройство и доступ к микрофону.", .microphone),
            ("Установи GigaAM в разделе «Модели».", .models),
            ("Не удалось загрузить GigaAM. Проверь модель в настройках.", .models),
            ("Разреши «Голосу» доступ к микрофону в настройках macOS.", .voice)
        ] {
            voice.start(model) { _, _, _, done in done(reason) }
            XCTAssertEqual(voice.settingsPage, page, reason)
        }
    }

    @MainActor func testCancellingInlineDictationDiscardsLateTextAndRestoresDraftControls() {
        let voice = Voice()
        let model = Model()
        model.threads[model.current].draft = "Уже написано"
        var deliver: ((String) -> Void)?, level: ((Float) -> Void)?, complete: ((String) -> Void)?
        voice.start(model) { _, receive, meter, done in
            deliver = receive
            level = meter
            complete = done
        }
        XCTAssertEqual(voice.hint, "Готовлю микрофон…")
        level?(0.08)
        XCTAssertEqual(voice.hint, "Диктовка")
        voice.stop()
        level?(0.03)
        XCTAssertTrue(voice.finishing)
        XCTAssertEqual(voice.hint, "Распознаю…")
        voice.cancel()
        voice.start(model) { _, _, _, _ in }
        deliver?("Пришло с опозданием")
        complete?("Старая ошибка")
        XCTAssertEqual(model.threads[model.current].draft, "Уже написано")
        XCTAssertTrue(voice.levels.allSatisfy { $0 == 0 })
        XCTAssertTrue(voice.active && !voice.finishing)
        XCTAssertEqual(voice.hint, "Готовлю микрофон…")
        voice.cancel()
    }

    @MainActor func testLatestMeetingNeverFallsBackToAnOlderTopicAndResolvesSubsecondCitations() async throws {
        let model = Model()
        model.demo = false
        model.meetings = [Minutes(name: "Бюджет", text: "Только старая встреча", date: .distantPast)]
        let latest = WorkspaceRecording(id: "new", name: "План", date: Date())
        model.recordingSource = WorkspaceRecordings(list: { _ in [latest] }, transcript: { _, _ in
            [.init(time: "00:12", speaker: "А", text: "Начало", key: "12.1#0"),
             .init(time: "00:12", speaker: "Б", text: "Утвердили план", key: "12.8#1")]
        })
        let absentResult = try await model.meetingAnswer("Что решили на последней встрече про бюджет?")
        let absent = try XCTUnwrap(absentResult)
        XCTAssertNil(absent.source)
        XCTAssertTrue(absent.text.contains("не нашёл"))
        let replyResult = try await model.meetingAnswer("Что решили на последней встрече?")
        let reply = try XCTUnwrap(replyResult)
        let ref = try XCTUnwrap(reply.source)
        XCTAssertEqual(ref.segmentKey, "12.8#1")
        model.view(ref)
        XCTAssertEqual(model.segmentKey, "12.8#1")
        let firstVisit = model.recordingVisit
        let altered = WorkspaceLine(time: "00:12", speaker: "Б", text: "Отклонили план", key: "12.8#1")
        let recorded = WorkspaceLine(time: "00:12", speaker: "Б", text: "Утвердили план", key: "12.8#2")
        XCTAssertNil(model.referencedLine(in: [altered]))
        XCTAssertEqual(model.referencedLine(in: [altered, recorded]), 1)
        XCTAssertNil(model.referencedLine(in: [recorded, recorded]))
        model.view(ref)
        XCTAssertNotEqual(firstVisit, model.recordingVisit)
        XCTAssertEqual(model.segmentKey, "12.8#1")
        model.attach(Attachment(latest))
        model.threads[model.current].draft = "Что решили про бюджет?"
        model.send()
        if let id = model.responding { await model.answerTasks[id]?.value }
        XCTAssertTrue(model.threads[model.current].messages.last?.answer.contains("не нашёл") == true)
        XCTAssertTrue(model.threads[model.current].messages.last?.citations.isEmpty == true)
        model.recordingSource = WorkspaceRecordings(list: { _ in [latest] }, transcript: { _, _ in
            [.init(time: "00:00", speaker: "А", text: "Привет")]
        })
        let missingResult = try await model.meetingAnswer("Что решили на последней встрече?")
        let missing = try XCTUnwrap(missingResult)
        XCTAssertNil(missing.source?.stamp)
        XCTAssertFalse(missing.text.contains("Привет"))
        XCTAssertTrue(missing.text.contains("Не нашёл"))
    }

    @MainActor func testSingleChatSelectsLatestRecordingAndKeepsItsCitationScoped() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let db = Library(location: file)
        let project = WorkspaceProject(id: UUID(), name: "А")
        db.activate(project)
        let a = db.m
        var authorized = true
        var reads = [String]()
        let recent = WorkspaceRecording(id: "new", name: "План", date: Date())
        let old = WorkspaceRecording(id: "old", name: "План", date: .distantPast)
        let source = WorkspaceRecordings(list: { id in id == project.id && authorized ? [old, recent] : [] },
          transcript: { id, key in
            XCTAssertEqual(id, project.id)
            reads.append(key)
            return [.init(time: "00:00", speaker: "А", text: "Начало"),
                    .init(time: "33:05", speaker: "Б", text: "Решили проверить расчёт \(key)")]
          })
        a.recordingSource = source
        a.meetings = [Minutes(name: "Вручную", text: "Старый текст", date: .distantPast)]
        a.threads[0].draft = "Что решили на последней встрече?"
        a.send()
        if let id = a.responding { await a.answerTasks[id]?.value }
        let message = try XCTUnwrap(a.threads[0].messages.last)
        XCTAssertTrue(message.answer.contains("расчёт new"))
        XCTAssertEqual(reads, ["new"])
        let link = try XCTUnwrap(message.citations.first)
        XCTAssertEqual(link.stamp, "33:05")
        a.view(link)
        XCTAssertEqual(a.viewedRecording, "new")
        XCTAssertNil(a.material)
        a.attach(Attachment(old))
        a.threads[0].draft = "Что решили?"
        a.send()
        if let id = a.responding { await a.answerTasks[id]?.value }
        XCTAssertEqual(a.threads[0].messages.last?.citations.first?.recordingID, "old")
        a.scope = "Только задачи"
        a.threads[0].draft = "Что решили на встрече?"
        a.send()
        XCTAssertEqual(reads, ["new", "old"])
        a.scope = "Весь проект"
        a.threads[0].draft = "черновик А"
        db.activate(.init(id: UUID(), name: "Б"))
        db.m.recordingSource = source
        XCTAssertTrue(db.m.threads[0].draft.isEmpty)
        db.m.threads[0].draft = "Что решили на последней встрече?"
        db.m.send()
        if let id = db.m.responding { await db.m.answerTasks[id]?.value }
        XCTAssertTrue(db.m.threads[0].messages.last?.citations.isEmpty == true)
        db.activate(project)
        XCTAssertEqual(a.threads[0].draft, "черновик А")
        authorized = false
        a.attach(link)
        a.send()
        XCTAssertTrue(a.threads[0].messages.last?.answer.contains("недоступна") == true)
        XCTAssertEqual(reads, ["new", "old"])
        db.persist()
        let restored = Library(location: file)
        XCTAssertEqual(restored.m.threads[0].messages.first?.citations.first?.recordingID, "new")
    }

    @MainActor func testAllMaterialsKeepOwnerIdentityAndFilterText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let library = Library(location: file)
        let demo = library.m
        let project = WorkspaceProject(id: UUID(), name: demo.name)
        library.activate(project)
        XCTAssertNotEqual(demo.uid, library.m.uid)
        XCTAssertTrue(library.m.work.isEmpty)
        XCTAssertTrue(library.m.letters.isEmpty)
        let meeting = Minutes(name: "Обсуждение", text: "срок согласован")
        library.m.meetings = [meeting]
        library.activate(project)
        XCTAssertEqual(library.projects.count, 2)
        XCTAssertNil(library.m.material)
        library.m.meetingsList()
        XCTAssertEqual(library.m.material, .project(project.id))
        library.m.open(.files)
        XCTAssertEqual(library.m.material, .projectSources(project.id))
        XCTAssertEqual(library.materials(includeFiles: true, ownerID: project.id).map(\.name), [meeting.name])
        let all = library.materials(includeFiles: true)
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(library.materials(includeFiles: false).count, 2)
        let row = try XCTUnwrap(all.first { $0.includes("СРОК согласован", after: nil) })
        XCTAssertFalse(row.includes("", after: .distantFuture))
        library.move(0)
        row.show()
        XCTAssertEqual(library.m.uid, project.id)
        XCTAssertEqual(library.m.viewedMeeting, meeting.id)
        XCTAssertNil(library.m.material)
        let original = try XCTUnwrap(all.first { $0.includes("Проверка лимитов", after: nil) })
        original.show()
        XCTAssertTrue(library.m === demo)
    }

    @MainActor func testReindexDoesNotDetachFileFromManagedFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("notes.txt")
        try "initial".write(to: url, atomically: true, encoding: .utf8)
        let model = Model()
        model.folders = [LinkFolder(url: folder)]
        await model.refresh()
        let item = try XCTUnwrap(model.docs.first)
        XCTAssertEqual(item.managed, true)
        try "new phrase".write(to: url, atomically: true, encoding: .utf8)
        model.receive([item.url], index: true)
        for _ in 0..<200 where model.importing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.importing)
        XCTAssertEqual(model.docs.first?.text, "new phrase")
        XCTAssertEqual(model.docs.first?.managed, true)
        let updated = try XCTUnwrap(model.docs.first)
        XCTAssertNotNil(updated.modified)
        XCTAssertEqual(updated.bytes, "new phrase".utf8.count)
        await model.refresh()
        XCTAssertEqual(model.docs.first?.modified, updated.modified)
        model.folders = []
        model.prune()
        XCTAssertTrue(model.docs.isEmpty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new phrase")
    }

    @MainActor func testRemovalKeepsSharedPreferencesButNotMeetingIdentity() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let db = Library(location: file)
        db.create("Другой", "")
        db.m.appearance = "Тёмная"
        db.m.showTasks = false
        db.m.length = "Кратко"
        db.m.scope = "Только задачи"
        db.m.scope = "Только встреча"
        db.m.threads[0].draft = "Вопрос"
        db.m.send()
        XCTAssertEqual(db.m.threads[0].draft, "Вопрос")
        db.m.scopeMeeting = UUID()
        db.remove(db.m)
        XCTAssertNil(db.m.scopeMeeting)
        XCTAssertEqual(db.m.scope, "Только задачи")
        db.remove(db.m)
        db.persist()
        let copy = Library(location: file)
        XCTAssertEqual(copy.m.appearance, "Тёмная")
        XCTAssertFalse(copy.m.showTasks)
        XCTAssertEqual(copy.m.length, "Кратко")
        XCTAssertEqual(copy.m.scope, "Только задачи")
    }

    func testPreferencesAreUniqueAndContainNoLibraryScreens() {
        let pages = PreferencePage.groups.flatMap(\.pages)
        XCTAssertEqual(pages.count, Set(pages).count, "Каждый раздел настроек должен встречаться ровно один раз")
        XCTAssertEqual(Set(pages), Set([.general, .appearance, .notifications, .hotkeys, .agent, .models, .automations,
                                        .voice, .microphone, .recording, .dictionary, .connections, .storage, .privacy]))
        XCTAssertFalse(pages.map(\.rawValue).contains("Память и контекст"))
        XCTAssertEqual(Set(pages), Set(PreferencePage.allCases))
        XCTAssertEqual(PreferencePage.groups.map(\.title), ["Приложение", "Искусственный интеллект", "Голос и звук", "Данные"])
        let removed = Set(["Записи на Mac", "Документы", "Без проекта", "История диктовки", "Статистика", "Обработка записей"])
        XCTAssertTrue(removed.isDisjoint(with: pages.map(\.rawValue)))
    }

    @MainActor func testMaterialNavigationPreservesDraftAndPreferences() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let db = Library(location: file)
        let m = db.m
        m.threads[m.current].draft = "незавершённый вопрос"
        let before = m.pane
        m.browse(.meetings)
        m.browse(.unassigned)
        m.browse(.preferences(.voice))
        XCTAssertTrue(m.settings)
        XCTAssertEqual(m.preference, .voice)
        XCTAssertEqual(m.material, .unassigned)
        m.settings = false
        m.back()
        XCTAssertNil(m.material)
        XCTAssertEqual(m.pane, before)
        XCTAssertEqual(m.threads[m.current].draft, "незавершённый вопрос")
        m.browse(.sources)
        m.open(.tasks)
        XCTAssertNil(m.material)
        m.browse(.project(UUID()))
        m.newChat()
        XCTAssertNil(m.material)
        m.showTasks = false
        m.appearance = "Тёмная"
        m.scope = "Только задачи"
        m.length = "Кратко"
        m.browse(.meetings)
        db.create("Другой проект", "")
        XCTAssertNil(m.material)
        db.persist()
        let reopened = Library(location: file)
        XCTAssertEqual(reopened.m.appearance, "Тёмная")
        XCTAssertFalse(reopened.m.showTasks)
        XCTAssertEqual(reopened.m.scope, "Только задачи")
        XCTAssertEqual(reopened.m.length, "Кратко")
    }

    @MainActor func testWindowControlsFollowHeaderAfterResize() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        let probe = WindowControlAlignment()
        window.contentView?.addSubview(probe)
        for width in [1050, 1460] {
            window.setContentSize(.init(width: width, height: width - 380))
            window.contentView?.layoutSubtreeIfNeeded()
            NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                let button = try XCTUnwrap(window.standardWindowButton(kind))
                let center = button.convert(button.bounds, to: nil).midY
                XCTAssertEqual(window.frame.height - center, 23, accuracy: 0.5)
            }
        }
    }

    @MainActor func testLengthAndPhrases() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let library = Library(location: url)
        library.m.length = "Кратко"
        library.persist()
        XCTAssertEqual(Library(location: url).m.length, "Кратко")
        let text = Model.concise([Model.decision, "В версии 2 признаки рассчитываются **раз в сутки** до 06:00."])
        XCTAssertTrue(text.contains("проверит расчёт на выборке"))
        XCTAssertTrue(text.contains("раз в сутки"))
        XCTAssertFalse(text.contains("*"))
        XCTAssertFalse(text.contains("…"))
    }
}
