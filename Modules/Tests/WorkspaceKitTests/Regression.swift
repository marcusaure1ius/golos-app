import AppKit

import XCTest
@testable import WorkspaceKit
final class Regression: XCTestCase {
  func testConstrainedMenuCanReachEveryRowInBothDirections() {
    // Independently count which entire 27-pt rows can be seen between the
    // two controls (including their 4-pt fades), without using a trackpad.
    for height: CGFloat in [76, 121, 199, 210, 351, 570] {
      for down in [true, false] {
        let count = 18
        let content = CGFloat(count * 27)
        var offset: CGFloat = down ? 0 : max(0, content - height)
        var seen = Set<Int>()
        for _ in 0..<100 {
          let view = ComposerMenuViewport(top: offset, height: height, content: content)
          let lower = offset + (view.above ? 20 : 0)
          let upper = offset + height - (view.below ? 20 : 0)
          for index in 0..<count where CGFloat(index * 27) >= lower && CGFloat((index + 1) * 27) <= upper {
            seen.insert(index)
          }
          let next = view.page(down: down)
          if !(down ? view.below : view.above) {
            XCTAssertEqual(next, offset)
            break
          }
          XCTAssertTrue(down ? next > offset : next < offset)
          offset = next
        }
        XCTAssertEqual(seen, Set(0..<count))
        XCTAssertEqual(offset, down ? max(0, content - height) : 0)
      }
    }
  }

  @MainActor func testComposerMenusLeaveTheUnsentDraftVisible() {
    let layers = Layers()
    let window = CGSize(width: 960, height: 635)
    let menu = CGSize(width: 261, height: 282)
    for height: CGFloat in [96, 170, 288] {
      let composer = CGRect(x: 488, y: window.height - height - 16, width: 456, height: height)
      for left: CGFloat in [497, 560, 870] {
        layers.anchor = CGRect(x: left, y: 581, width: 28, height: 28)
        let point = layers.menuCenter(size: menu, window: window, composer: composer)
        XCTAssertGreaterThanOrEqual(point.x - menu.width / 2, composer.minX)
        XCTAssertLessThanOrEqual(point.x + menu.width / 2, composer.maxX)
        XCTAssertLessThanOrEqual(point.y + menu.height / 2, composer.minY - 5)
        XCTAssertGreaterThanOrEqual(point.y - menu.height / 2, 8)
      }
    }
    // The toolbar lives outside the composer. Its menu opens below the button.
    let composer = CGRect(x: 488, y: 523, width: 456, height: 96)
    layers.anchor = CGRect(x: 903, y: 9, width: 28, height: 28)
    let point = layers.menuCenter(size: menu, window: window, composer: composer)
    XCTAssertGreaterThanOrEqual(point.y - menu.height / 2, layers.anchor.maxY + 5)
    XCTAssertLessThanOrEqual(point.x + menu.width / 2, window.width - 8)
  }

  @MainActor func testUnifiedFlows() async throws {
    let cal = MonthPicker.calendar
    let february = try XCTUnwrap(cal.date(from: DateComponents(year: 2024, month: 2, day: 29)))
    let cells = MonthPicker.days(february)
    XCTAssertEqual(cells.compactMap { $0 }.count, 29)
    XCTAssertEqual(cells.firstIndex(where: { $0 != nil }), 3)
    XCTAssertEqual(cells[31], february)
    let sunday = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 2, day: 1)))
    XCTAssertEqual(MonthPicker.days(sunday)[6], sunday)
    XCTAssertEqual(cal.component(.day, from: try XCTUnwrap(MonthPicker.preset("В пятницу", now: sunday))), 6)
    XCTAssertEqual(cal.component(.day, from: try XCTUnwrap(MonthPicker.preset("Завтра", now: february))), 1)
    XCTAssertNil(MonthPicker.preset("Без срока"))

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(location: root.appending(path: "test.json"))
    let owner = db.m
    let legacy = "На встрече решили считать признаки при каждом платеже. Антон проверит выборку к пятнице. Тебе осталось уточнить окно наблюдения."
    let saved = Conversation.Exchange(question: "Что решили на встрече?", answer: legacy, citations: [.init(.meeting)])
    var oldShort = Conversation.Exchange(question: "Решения", answer: "Признаки считаем при каждом платеже. Антон обновит схему и к пятнице проверит расчёт на выборке.")
    oldShort.citations = [.talk("32:14"), .talk("33:05")]
    owner.threads[0].messages = [saved, oldShort]
    db.create("Отдельный проект", "")
    let other = db.m
    other.threads[0].messages = [saved]
    XCTAssertGreaterThan(db.unread, 0)
    XCTAssertEqual(db.unread, owner.unread)
    let count = db.unread
    owner.letters[0].dismissed = true
    XCTAssertEqual(db.unread, count - 1)
    owner.letters[0].dismissed = false
    db.visit(owner) { owner.discuss(0) }
    XCTAssertTrue(db.m === owner)
    XCTAssertEqual(db.unread, count - 1)
    XCTAssertNotNil(owner.threads[owner.current].alertText)
    db.persist()
    let restored = Library(location: db.url)
    let reply = try XCTUnwrap(restored.m.threads[0].messages.first)
    XCTAssertEqual(reply.id, saved.id)
    XCTAssertEqual(restored.m.threads[0].messages[1].citations.compactMap(\.stamp), ["32:14", "32:38", "33:05"])
    XCTAssertEqual(reply.question, saved.question)
    XCTAssertTrue(reply.answer.contains("проверит расчёт на выборке"))
    XCTAssertEqual(reply.citations.compactMap(\.stamp), ["32:14", "32:38", "33:05"])
    XCTAssertEqual(restored.projects[1].threads[0].messages.first?.answer, legacy)
    for source in reply.citations {
      restored.m.view(source)
      XCTAssertEqual(restored.m.moment, source.stamp)
    }
    let quick = QuickController(library: db)
    quick.beginPull()
    quick.pull(180)
    XCTAssertEqual(quick.progress, 0.5, accuracy: 0.01)
    quick.pull(800)
    XCTAssertEqual(quick.progress, 1)
    quick.beginPull()
    quick.pull(-400)
    XCTAssertTrue(quick.small)
    quick.input = "Черновик"
    let draft = owner.threads[owner.current].draft
    quick.voice.start(owner, quick: true) { _, receive, _, done in
      receive("голосом")
      done("")
    }
    XCTAssertEqual(quick.input, "Черновик голосом")
    XCTAssertEqual(owner.threads[owner.current].draft, draft)
    var callback: ((String) -> Void)?
    quick.voice.start(owner, quick: true) { _, receive, _, _ in callback = receive }
    quick.close()
    callback?("опоздало")
    XCTAssertEqual(quick.input, "Черновик голосом")
    db.pending?.cancel()
  }

  @MainActor func testWorkspace() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(
      path: "FocusSuite-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func check(_ condition: Bool, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
      // The CI runner may suppress stdout. Keep the failed scenario and
      // its exact call site in the XCTest diagnostic itself.
      XCTAssertTrue(condition, title, file: file, line: line)
    }
    let storage = dir.appending(path: "Test.json")
    let db = Library(location: storage)
    let first = db.m
    check(
      first.name == "ML-модели" && first.work.map(\.id) == [24, 25, 26, 23],
      "Фикстура v1 и порядок задач")
    first.threads[0].draft = "Не отправлять"
    first.newChat()
    check(
      first.current != 0 && first.threads[0].draft == "Не отправлять",
      "Новый чат сохраняет предыдущий черновик")
    first.attach(Attachment(.doc))
    first.attach(Attachment(.doc))
    first.threads[first.current].draft = "Что указано в документе?"
    first.send()
    let msg = first.threads[first.current].messages.first
    check(
      msg?.files.map(\.name) == ["Схема обработки платежа"] && msg?.citations.isEmpty == true,
      "Вложение у автора, без дубля в источниках агента")
    check(first.threads[first.current].attachments.isEmpty, "Очистка строки ввода")
    first.threads[first.current].draft = "Какие задачи открыты?"
    first.send()
    let second = first.threads[first.current].messages.last
    check(
      second?.files.isEmpty == true && second?.citations.first?.kind == .tasks
        && second?.answer.contains("ML-23") == false && second?.answer.contains("ML-24") == true,
      "Новый вопрос не наследует вложение, закрытые задачи исключены")
    first.attach(Attachment(first.work[0]))
    first.select(2)
    first.threads[first.current].draft = "Статус?"
    first.send()
    check(
      first.threads[first.current].messages.last?.answer.contains("ML-24") == true,
      "Привязка к выбранной задаче переживает смену вкладки")
    first.back()
    first.forward()
    check(first.threads[first.current].messages.count == 3, "История переписки после переходов")
    first.letters[0].read = true
    check(first.unread == 1, "Счётчик непрочитанных")
    db.create("Тест", "Проект без данных")
    let other = db.m
    check(
      other.work.isEmpty && other.docs.isEmpty && other.letters.isEmpty && other.threads.count == 1
        && !other.right, "Чистый проект без демоданных")
    other.newTask()
    other.draftTask = "    "
    other.create()
    check(other.work.isEmpty, "Пустая задача отклонена")
    other.draftTask = "Собрать отчёт"
    other.create()
    check(
      other.work.first?.name == "Собрать отчёт" && other.pane == .task,
      "После создания открывается задача")
    other.draftPart = "Проверка"
    other.addPart()
    if !other.work.isEmpty && !other.work[0].parts.isEmpty { other.work[0].parts[0].done = true }
    check(other.work.first?.completed == 1, "Подзадача учитывается в прогрессе")
    other.close(.task)
    other.close(.tasks)
    check(!other.right && !other.expanded, "Закрытие последней вкладки")
    other.threads[0].draft = "Что решили на встрече?"
    other.send()
    check(
      other.threads[0].messages.last?.answer.contains("Антон") == false
        && other.threads[0].messages.last?.citations.isEmpty == true,
      "В новом проекте нет ответов о чужих встречах")
    let file = dir.appending(path: "Synthetic.txt")
    try "Проверочная фраза: КЕДР 3729.".write(to: file, atomically: true, encoding: .utf8)
    other.receive([file, file], index: false)
    while other.importing { try await Task.sleep(for: .milliseconds(5)) }
    check(
      other.docs.isEmpty && other.threads[0].attachments.count == 1,
      "Разовое вложение не индексируется")
    other.threads[0].attachments = []
    other.receive([file, file], index: true)
    while other.importing { try await Task.sleep(for: .milliseconds(5)) }
    check(
      other.docs.count == 1 && other.docs.first?.matches("кедр") == true
        && other.docs.first?.matches("ель") == false, "Локальный поиск, регистр и дедупликация")
    other.threads[0].draft = "кедр"
    other.send()
    check(
      other.threads[0].messages.last?.answer.contains("3729") == true
        && other.threads[0].messages.last?.citations.first?.url == file,
      "Ответ указывает на найденный документ")
    try "Только Сосна".write(to: file, atomically: true, encoding: .utf8)
    other.receive([file], index: true)
    while other.importing { try await Task.sleep(for: .milliseconds(5)) }
    check(
      other.docs.count == 1 && other.docs.first?.matches("кедр") == false
        && other.docs.first?.matches("сосна") == true, "Повторная индексация удаляет старую версию")
    db.move(0)
    check(
      db.m.work.count == 4 && db.m.docs.isEmpty && db.m.threads[0].draft == "Не отправлять",
      "Возврат в исходный проект")
    db.persist()
    let restored = Library(location: storage)
    check(
      restored.projects.count == 2 && restored.projects.last?.work.first?.completed == 1
        && restored.projects.last?.docs.first?.matches("Сосна") == true, "Восстановление из JSON")
    check(
      restored.m.threads.last?.messages.first?.files.first?.kind == .doc,
      "Вложение в истории после перезапуска")
    let corrupt = dir.appending(path: "broken.json")
    try Data("broken".utf8).write(to: corrupt)
    let failed = Library(location: corrupt)
    failed.persist()
    let preserved = try String(contentsOf: corrupt, encoding: .utf8)
    check(
      !failed.saveError.isEmpty && preserved == "broken", "Повреждённое хранилище не перезаписано")
    check(
      Block.parse("## Заголовок\n- Один\n  - Два\n---\n> Ссылка") == [
        .heading(2, "Заголовок"), .bullet(0, "•", "Один"), .bullet(1, "•", "Два"), .line,
        .quote("Ссылка"),
      ], "Markdown и вложенность")
    check(
      Block.parse("| A | B |\n|---|---|\n| 1 | 2 |") == [.table([["A", "B"], ["1", "2"]])],
      "Столбцы таблицы")
    check(
      Block.parse("~~~swift\nlet v = 0\n~~~") == [.code("swift", "let v = 0")],
      "Содержимое блока кода")
    let sandbox = Library(location: dir.appending(path: "projects.json"))
    let a = sandbox.m
    let quick = QuickController(library: sandbox)
    quick.input = "Вопрос из первого проекта"
    sandbox.create("   Пример 06299  ", "")
    check(
      sandbox.m.name == "Пример 06299" && quick.input.isEmpty,
      "Отдельный черновик панели и полное название")
    sandbox.create("пример 06299", "")
    sandbox.create("  ", "")
    check(sandbox.projects.count == 2, "Пробелы и дубликаты не создают проект")
    let b = sandbox.m
    b.threads[0].title = "Проверка 12"
    b.newChat()
    check(b.current == 1 && b.threads.count == 2, "Именованный пустой чат остаётся отдельным")
    b.show(0)
    b.threads[0].draft = "Запрос"
    b.send()
    check(b.threads[0].title == "Проверка 12", "Первый вопрос не заменяет ручное название")
    quick.input = "Другой проект"
    sandbox.move(0)
    check(quick.input == "Вопрос из первого проекта", "Возврат не теряет быстрый вопрос")
    a.newTask()
    a.draftTask = "Отмена"
    a.fromAnswer = "Текст ответа"
    a.search = true
    check(!a.cancelEditor() && a.adding, "Поиск защищает форму под ним")
    a.search = false
    a.expanded = true
    check(
      a.cancelEditor() && a.expanded && !a.adding && a.fromAnswer.isEmpty && a.draftTask.isEmpty,
      "Отмена задачи в развёрнутой панели")
    a.newTask()
    a.draftTask = "Регресс"
    a.create()
    check(a.work.last?.note == "", "Отменённая цитата не попала в новую задачу")
    a.select(0)
    a.addingPart = true
    a.draftPart = "Не добавлять"
    check(
      a.cancelEditor() && a.draftPart.isEmpty && a.work[0].parts.count == 3,
      "Отмена подзадачи очищает черновик")
    let savedStages = a.work.map(\.stage)
    a.moveTask(24, to: nil)
    a.moveTask(-1, to: .done)
    check(a.work.map(\.stage) == savedStages, "Отпускание вне колонок и чужой идентификатор")
    a.moveTask(24, to: .done)
    check(
      a.task.stage == .done && a.work[1].stage == .planned && a.work[0].completed == 1,
      "Перенос сохраняет подзадачи и не меняет соседей")
    a.moveTask(24, to: .doing)
    check(a.work.map(\.stage) == savedStages, "Обратный перенос")
    check(
      a.exampleSources("модели платежей") == [.meeting] && b.exampleSources("").isEmpty,
      "Встреча участвует в выдаче только своего проекта")
    let emptyFile = dir.appending(path: "Blank.txt")
    try "   ".write(to: emptyFile, atomically: true, encoding: .utf8)
    check(LocalDoc.extract(emptyFile).status == "Пустой файл", "Пустой TXT отличается от скана PDF")
    try Data([255, 254, 245]).write(to: emptyFile)
    check(
      LocalDoc.extract(emptyFile).status == "Не удалось прочитать",
      "Ошибочная кодировка не считается пустым файлом")
    let layer = Layers()
    let left = UUID()
    let right = UUID()
    layer.tooltip(left, "Первая", .zero, true)
    try await Task.sleep(for: .milliseconds(75))
    check(layer.hint == nil, "Подсказка не мигает при быстром движении")
    layer.tooltip(right, "Вторая", .zero, true)
    let show = try XCTUnwrap(layer.timer)
    layer.tooltip(left, "Первая", .zero, false)
    await show.value
    check(layer.hint == "Вторая", "Уход с предыдущей кнопки не удаляет актуальную подсказку")
    layer.tooltip(right, "Вторая", .zero, false)
    check(layer.hint == nil && layer.hovered == nil, "Подсказка исчезает при уходе")
    layer.tooltip(left, "Первая", .zero, true)
    let pending = try XCTUnwrap(layer.timer)
    layer.dismiss()
    await pending.value
    check(pending.isCancelled, "Задача отложенной подсказки отменена при смене экрана")
    check(layer.hint == nil, "Смена экрана отменяет отложенную подсказку")
    let composer = CGRect(x: 324, y: 712, width: 510, height: 163)
    let point = layer.tipPoint(
      for: CGRect(x: 333, y: 838, width: 28, height: 28), width: 214, window: 1460, rail: 308, composer: composer)
    check(
      point.y + 15 < 712 && point.x - 107 >= 324,
      "Подсказка вложения оставляет черновик и соседнюю панель открытыми")
    let edge = layer.tipPoint(
      for: CGRect(x: 1422, y: 9, width: 28, height: 28), width: 183, window: 1460, rail: 308, composer: composer)
    check(
      edge.x + 92 < 1460 && edge.y - 15 > 37, "Подсказка у правого края остаётся в окне под кнопкой"
    )
    sandbox.pending?.cancel()
    let demo = Model()
    check(demo.exampleSources("Проверка лимитов") == [.doc], "Поиск заголовка шага по содержимому")
    check(
      demo.exampleSources("Считаем признаки онлайн") == [.meeting], "Поиск фразы внутри расшифровки"
    )
    check(demo.exampleSources("крокодил").isEmpty, "Посторонняя фраза не даёт результата")
    demo.threads[0].draft = "Что решили на встрече?"
    demo.send()
    let reply = demo.threads[0].messages.last!
    check(
      reply.answer.contains("проверит расчёт на выборке")
        && reply.citations.compactMap(\.stamp) == ["32:14", "32:38", "33:05"],
      "Три проверяемые ссылки и точный смысл")
    if let ref = reply.citations.last { demo.view(ref) }
    check(demo.moment == "33:05" && !demo.listing, "Переход к обязательству")
    demo.meetingsList()
    check(demo.listing, "Переход к списку")
    demo.threads[0].draft = "Уточни"
    demo.discuss(0)
    demo.discuss(0)
    check(
      demo.threads[0].draft == "Уточни" && demo.unread == 1
        && demo.threads[0].attachments.count == 1,
      "Обсуждение сохраняет черновик и учитывается один раз")
    demo.send()
    check(
      demo.threads[0].messages.last?.notice?.contains("расходится") == true
        && demo.threads[0].alertText == nil, "Уведомление остаётся у сообщения")
    demo.propose(reply.answer, reply.citations)
    check(demo.similar?.code == "ML-24" && demo.validTask, "Черновик показывает похожую задачу")
    demo.fromAnswer = "Изменил"
    demo.create()
    check(
      demo.task.note == "Изменил" && demo.task.links?.last?.stamp == "33:05",
      "Проверенное описание и ссылки сохранены")
    let high = demo.task.id
    demo.eraseTask(high)
    demo.newTask()
    demo.draftTask = "   "
    check(!demo.validTask, "Пробельное название не разрешает создание")
    demo.draftTask = "Другая"
    demo.create()
    check(demo.task.id > high, "Переиспользование кодов исключено")
    demo.eraseChat(0)
    demo.eraseTask(24)
    demo.show(0)
    check(demo.task.id == 25 && demo.threads[0].topic == 25, "После удаления связи не сдвигаются")
    for id in demo.work.map(\.id) { demo.eraseTask(id) }
    demo.discuss(2)
    demo.open(.task)
    check(demo.work.isEmpty && demo.pane == .tasks, "Демо без задач открывает список")
    let temp = Library(location: dir.appending(path: "Second.json"))
    temp.create("Дельта", "")
    let x = temp.m
    x.meetings = [
      Minutes(name: "Апрель", text: "Код Лимон 57"), Minutes(name: "Май", text: "Код Арбуз 85"),
    ]
    x.scope = "Только встреча"
    x.scopeMeeting = x.meetings[1].id
    x.threads[0].draft = "Код"
    x.send()
    check(
      x.threads[0].messages.last?.answer.contains("Арбуз") == true
        && x.threads[0].messages.last?.answer.contains("Лимон") == false,
      "Выбранная встреча ограничивает контекст")
    x.eraseChat(0)
    check(
      x.current == 0 && x.threads.count == 1 && x.threads[0].messages.isEmpty,
      "Удалён последний чат")
    let voice = Voice()
    x.threads[0].draft = "Уже"
    voice.start(x) { _, deliver, _, done in
      deliver("тестовая диктовка")
      done("")
    }
    voice.stop()
    check(
      !voice.active && x.threads[0].draft.hasPrefix("Уже ") && x.threads[0].messages.isEmpty,
      "Тестовый голос дополняет черновик без отправки")
    let root = dir.appending(path: "Folder", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let original = root.appending(path: "One.txt")
    let next = root.appending(path: "Two.txt")
    x.folders = [LinkFolder(url: root)]
    await x.refresh()
    try "Сатурн".write(to: original, atomically: true, encoding: .utf8)
    await x.refresh()
    check(x.docs.count == 1 && x.docs[0].matches("Сатурн"), "Новый файл в подключённой папке")
    try "Сигнал 988".write(to: original, atomically: true, encoding: .utf8)
    await x.refresh()
    check(
      x.docs.count == 1 && x.docs[0].matches("988") && !x.docs[0].matches("Сатурн"),
      "Обновление текста файла")
    x.folders[0].paused = true
    try FileManager.default.moveItem(at: original, to: next)
    await x.refresh()
    check(x.docs.first?.url == original, "Пауза синхронизации")
    x.folders[0].paused = false
    await x.refresh()
    check(x.docs.map(\.url) == [next], "Переименование без старого совпадения")
    temp.editing = x
    temp.creating = true
    temp.create("Новый проект 07", "Заметка")
    temp.persist()
    let again = Library(location: temp.url)
    check(
      again.m.name == "Новый проект 07" && again.m.folders.first?.url == root
        && again.m.meetings.count == 2, "Переименование и подключение пережили перезапуск")
    try FileManager.default.removeItem(at: next)
    await x.refresh()
    check(x.docs.isEmpty, "Удаление файла снимает его с индекса")
    try "Оригинал".write(to: original, atomically: true, encoding: .utf8)
    await x.refresh()
    x.exclude(original)
    await x.refresh()
    check(x.docs.isEmpty, "Исключённый файл не возвращается")
    temp.remove(x)
    check(
      temp.projects.count == 1 && temp.m.demo
        && FileManager.default.fileExists(atPath: original.path),
      "Удаление проекта сохраняет оригиналы")
    temp.remove(temp.m)
    check(!temp.m.demo && temp.m.work.isEmpty, "Удаление последнего проекта безопасно")
    temp.pending?.cancel()
    let pair = Model()
    pair.attach(Attachment(.meeting))
    pair.attach(Attachment(.doc))
    pair.length = "Кратко"
    pair.threads[0].draft = "Проверить расчёт"
    pair.send()
    let brief = pair.threads[0].messages.last?.answer ?? ""
    check(
      !brief.contains("*") && brief.contains("раз в сутки") && brief.contains("платеже"),
      "Краткий ответ сохраняет оба материала без оборванных маркеров")
    let tip = layer.tipPoint(
      for: CGRect(x: 270, y: 54, width: 28, height: 28), width: 90, window: 1460, rail: 308)
    check(tip.y > 96, "Подсказка поиска не закрывает навигацию")
    let rounded = [
      "tray", "doc.text", "folder", "folder.fill", "bubble.left", "plus.square",
      "square.and.pencil", "doc.on.doc", "books.vertical", "pencil", "text.quote", "sidebar.left",
      "sidebar.right", "checklist", "checkmark.circle", "chevron.down", "chevron.left",
      "chevron.right",
    ]
    for key in rounded {
      guard let path = Glyph.outline(key) else {
        check(false, "Нет контура " + key)
        continue
      }
      var curved = false
      path.forEach { element in
        switch element {
        case .quadCurve, .curve: curved = true
        default: break
        }
      }
      let bounds = path.boundingRect
      // Reserve at least half of a 1.45 pt stroke on every side.
      let safe = CGRect(x: 0.73, y: 0.73, width: 18.54, height: 18.54)
      check(
        curved && bounds.width > 4 && bounds.height > 4 && safe.contains(bounds),
        "Скругление и поля " + key)
    }
    db.pending?.cancel()
  }
}
