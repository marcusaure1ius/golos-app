import XCTest
@testable import WorkspaceKit

final class TaskWorkflowTests: XCTestCase {
  private var sunday: Date {
    TaskDeadline.calendar.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 18))!
  }

  @MainActor func testAttachedFileAlsoCitedInAnswerHasOnePreciseLinkInDraft() async throws {
    let m = Model.empty(name: "Логистика")
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
    let body = "До среды Полина проверит упаковку."
    try body.write(to: path, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: path) }
    let doc = LocalDoc(url: path, text: body, status: "В индексе")
    m.docs = [doc]
    m.threads[0].attachments = [Attachment(doc)]
    m.threads[0].draft = "Скажи, кто проверит упаковку?"
    m.send()
    if let job = m.responding { await m.answerTasks[job]?.value }
    let message = try XCTUnwrap(m.threads[0].messages.last)
    XCTAssertEqual(message.files.count, 1)
    XCTAssertEqual(message.citations.count, 1)
    let ref = try XCTUnwrap(message.citations.first)
    XCTAssertNotNil(ref.segmentKey)
    m.propose(message.answer, message.citations + message.files, origin: message.id)
    XCTAssertEqual(m.links, [ref])
    XCTAssertEqual(m.taskDraft.offer?.person, "Полина")
    // The focused title field may write back its current value on focus.
    let title = m.draftTask
    m.draftTask = title
    XCTAssertEqual(m.taskDraft.offer?.person, "Полина")
    let note = m.fromAnswer
    m.fromAnswer = note
    XCTAssertEqual(m.taskDraft.offer?.person, "Полина")
    XCTAssertEqual(m.threads[0].messages.last?.files, [Attachment(doc)])
    m.cancelTask()
    var other = ref
    other.segmentKey = "text#1"
    var revised = doc
    revised.text = "Новый документ."
    var foreign = Attachment(doc)
    foreign.ownerID = UUID()
    m.propose(message.answer, [Attachment(doc), ref, ref, other, Attachment(revised), foreign], origin: message.id)
    XCTAssertEqual(m.links, [ref, other, Attachment(revised), foreign])
    XCTAssertNil(m.taskDraft.offer)
  }

  @MainActor func testTaskAnswerDoesNotStripComparisonsOrLiteralMarkdownFromTheOriginalNote() throws {
    let model = Model.empty(name: "Условия")
    let input = "> 40 единиц\n**Важно**\n\n> 50 единиц для второго этапа"
    model.work = [Work(id: 1, name: "Приёмка", note: input, prefix: "T")]
    model.threads[0].draft = "Покажи T-1"
    model.send()
    let message = try XCTUnwrap(model.threads[0].messages.last)
    XCTAssertTrue(message.answer.contains(input))
    model.propose(message.answer, message.citations, origin: message.id)
    XCTAssertTrue(model.taskDraft.note.contains(input), model.taskDraft.note)
    XCTAssertEqual(model.work.first?.note, input)
  }

  @MainActor func testLocalDraftUnwrapsOnlyPresentationAddedAroundVerbatimQuotes() throws {
    let model = Model.empty(name: "Тест")
    let source = Attachment(URL(fileURLWithPath: "/tmp/Условия.txt"))
    let formatted = "**Похожий фрагмент**\n\n> 2 ** 3 = 8\n> > 40 единиц\n> **Важно**\n> \n> Стоимость > 500 ₽"
    let expected = "Похожий фрагмент\n2 ** 3 = 8\n> 40 единиц\n**Важно**\n\nСтоимость > 500 ₽"
    let body = "2 ** 3 = 8\n> 40 единиц\n**Важно**\n\nСтоимость > 500 ₽"
    let evidence = Evidence(link: source, title: "Условия", text: body)
    let excerpt = LocalAnswerEngine.answer([.init(source: evidence, score: 1, ordinal: 0, body: body, partial: true)], files: [])
    XCTAssertEqual(excerpt.text, formatted)
    for mode: ReplyMode in [.local, .sources, .direct] {
      var exchange = Conversation.Exchange(question: "Какие условия?", answer: "", mode: mode)
      if mode == .local {
        exchange.finish(excerpt)
      } else {
        exchange.finish(LocalAnswer(text: formatted, sources: [source]))
      }
      let message = try JSONDecoder().decode(Conversation.Exchange.self, from: JSONEncoder().encode(exchange))
      model.threads[model.current].messages.append(message)
      model.propose(formatted, [source], origin: message.id)
      XCTAssertEqual(model.taskDraft.note, mode == .local ? expected : formatted)
      XCTAssertEqual(model.taskDraft.links, [source])
      XCTAssertEqual(model.threads[model.current].messages.last?.answer, formatted)
      model.cancelTask()
    }
    model.propose(formatted, [source])
    XCTAssertEqual(model.taskDraft.note, formatted)
  }

  @MainActor func testQuotedAssignmentBelongsToTheReviewedTaskOnly() throws {
    let m = Model.empty(name: "Логистика")
    let ref = Attachment(URL(fileURLWithPath: "/tmp/Перевозка.txt"))
    let origin = UUID()
    let sentence = "До среды Полина проверит упаковку."
    m.propose("> " + sentence, [ref], origin: origin)
    XCTAssertTrue(m.work.isEmpty)
    XCTAssertEqual(m.draftTask, "Проверить упаковку")
    XCTAssertEqual(m.fromAnswer, sentence)
    XCTAssertEqual(m.person(for: .draft), "Без исполнителя")
    XCTAssertEqual(m.due(for: .draft), TaskDeadline.none)
    XCTAssertEqual(m.links, [ref])
    // Nothing is assigned until the user accepts the displayed fields.
    let match = try XCTUnwrap(m.taskDraft.offer)
    XCTAssertEqual(match.person, "Полина")
    XCTAssertTrue(match.relative)
    let encoded = try JSONEncoder().encode(m.taskDraft)
    m.taskDraft = try JSONDecoder().decode(TaskDraft.self, from: encoded)
    XCTAssertEqual(m.taskDraft.offer, match)
    var detached = m.taskDraft
    detached.links.removeAll()
    detached.apply(match)
    XCTAssertNil(detached.offer)
    XCTAssertEqual(detached.assignee, "Без исполнителя")
    m.taskDraft.apply(match)
    XCTAssertNil(m.taskDraft.offer)
    XCTAssertEqual(m.person(for: .draft), "Полина")
    XCTAssertEqual(m.due(for: .draft), match.due)
    XCTAssertTrue(m.work.isEmpty)
    m.assign("Юлия", to: .draft)
    m.create()
    let created = try XCTUnwrap(m.work.first)
    XCTAssertEqual(created.who, "Юлия")
    XCTAssertEqual(created.note, sentence)
    XCTAssertEqual(created.origin, origin)
    XCTAssertEqual(created.links, [ref])
    m.propose("> " + sentence, [ref], origin: origin)
    XCTAssertFalse(m.adding)
    XCTAssertEqual(m.work.count, 1)
  }

  func testQuotedFieldsAreOptionalAndNeverOverwriteManualEdits() throws {
    for (quote, title, name, due) in [
      ("До среды Полина проверит упаковку.", "Проверить упаковку", "Полина", "30 декабря 2026"),
      ("Мария Белова подготовит документы к пятнице.", "Подготовить документы", "Мария Белова", "1 января 2027"),
      ("В четверг Виктор отвезёт коробки в мастерскую.", "Отвезти коробки в мастерскую", "Виктор", "31 декабря 2026"),
      ("Иван отправит акты до 15 января 2027.", "Отправить акты", "Иван", "15 января 2027")
    ] {
      let draft = try XCTUnwrap(TaskDraft.quotedAssignment("> " + quote, now: sunday))
      let offer = try XCTUnwrap(draft.offer)
      XCTAssertEqual(offer.person, name)
      XCTAssertEqual(offer.due, due)
      XCTAssertEqual(offer.relative, name != "Иван")
      XCTAssertEqual(draft.title, title)
      var revised = draft
      revised.assignee = "Я"
      revised.apply(offer)
      XCTAssertEqual(revised.assignee, "Я")
      XCTAssertEqual(revised.due, TaskDeadline.none)
      revised = draft
      revised.due = "28 декабря 2027"
      revised.apply(offer)
      XCTAssertEqual(revised.due, "28 декабря 2027")
      XCTAssertEqual(revised.assignee, "Без исполнителя")
      revised = draft
      revised.note = "Поручение изменилось"
      XCTAssertNil(revised.offer)
      revised = draft
      revised.title = "Другое поручение"
      XCTAssertNil(revised.offer)
    }
    for input in [
      "До среды Полина проверит упаковку.", "> До среды Полина не проверит упаковку.",
      "> До среды Полина проверит упаковку?", "> В среду Полина проверит завтра упаковку", "> До среды Полина проверит упаковку и Олег отвезёт коробки.",
      "> Полина проверит упаковку до 31 февраля 2027.", "> Полина проверит упаковку.",
      "> До среды Полина проверит упаковку.\n> Олег проверит пломбу.",
      "> В среду Полина проверит упаковку к пятнице.", "> В среду кто проверит упаковку?",
      "> До среды команда проверит упаковку.", "> В среду Она проверит упаковку.",
      "> Затем Виктор отправит акты к пятнице.", "> Инженер Полина проверит упаковку до среды.",
      "> В итоге Виктор отправит акты до пятницы.", "> Сначала Мария подготовит документы к среде.",
      "> Возможно Иван подпишет документы в четверг.", "> Склад отправит коробки в среду."
    ] {
      XCTAssertNil(TaskDraft.quotedAssignment(input, now: sunday), input)
    }
  }

  func testCalendarDayIsStableAtYearEndAndAcrossMidnight() throws {
    let day = sunday
    for (input, stored) in [("Завтра", "28 декабря 2026"), ("В пятницу", "1 января 2027"),
                            ("Сегодня", "27 декабря 2026"), ("Через неделю", "3 января 2027")] {
      XCTAssertEqual(TaskDeadline.freeze(input, now: day), stored)
      let date = try XCTUnwrap(TaskDeadline.date(stored, now: day))
      XCTAssertEqual(TaskDeadline.string(date), stored)
      XCTAssertEqual(TaskDeadline.label(stored, now: date), "Сегодня")
    }
    XCTAssertEqual(TaskDeadline.string(try XCTUnwrap(TaskDeadline.date("на 29 февраля", now: day))), "29 февраля 2028")
    XCTAssertNil(TaskDeadline.date("31 апреля 2027", now: day))
    XCTAssertNil(TaskDeadline.date("29 февраля 2027", now: day))
    XCTAssertNil(TaskDeadline.date("Без срока", now: day))
    XCTAssertFalse(Work(id: 1, name: "Звонок", stage: .done, due: "24 декабря 2026").isOverdue(on: day))
  }

  func testTaskSyntaxOnlyTakesExplicitAndValidMetadata() throws {
    let now = sunday
    for (input, title, due) in [
      ("Создай задачу: Согласовать тариф до пятницы", "Согласовать тариф", "1 января 2027"),
      ("Добавь задачу проверить отчёт на завтра", "проверить отчёт", "28 декабря 2026"),
      ("Заведи задачу — Позвонить через 2 дня", "Позвонить", "29 декабря 2026"),
      ("Создай задачу: Связаться с командой через 3 недели", "Связаться с командой", "17 января 2027"),
      ("Создай задачу: Согласовать договор до 2027-01-05", "Согласовать договор", "5 января 2027"),
      ("Новая задача «Релиз в пятницу»", "Релиз в пятницу", "Без срока"),
      ("Поставь задачу: Передать макет к 18 января", "Передать макет", "18 января 2027"),
      ("Создать задачу: Показать смету, срок 15.01.2027", "Показать смету", "15 января 2027"),
      ("Создай задачу: Напомнить 31 апреля 2027", "Напомнить 31 апреля 2027", "Без срока")
    ] {
      let command = try XCTUnwrap(TaskDraft.command(input, now: now))
      XCTAssertEqual(command.title, title, input)
      XCTAssertEqual(command.due, due, input)
      XCTAssertEqual(command.assignee, "Я")
    }
    for (fields, due) in [("исполнитель Анна, срок завтра", "28 декабря 2026"),
                           ("исполнитель Анна до пятницы", "1 января 2027"),
                           ("срок 2.1, исполнитель Анна", "2 января 2027")] {
      let parsed = try XCTUnwrap(TaskDraft.command("Создай задачу: Отчёт, " + fields, now: now))
      XCTAssertEqual(parsed.title, "Отчёт")
      XCTAssertEqual(parsed.assignee, "Анна")
      XCTAssertEqual(parsed.due, due)
    }
    let software = try XCTUnwrap(TaskDraft.command("Создай задачу: Установить версию 2.1", now: now))
    XCTAssertEqual(software.title, "Установить версию 2.1")
    XCTAssertEqual(software.due, TaskDeadline.none)
    let assigned = try XCTUnwrap(TaskDraft.command("Создай задачу: Сверить прогноз до пятницы, исполнитель — Ирина Белова", now: now))
    XCTAssertEqual(assigned.assignee, "Ирина Белова")
    XCTAssertEqual(assigned.due, "1 января 2027")
    XCTAssertEqual(assigned.title, "Сверить прогноз")
    XCTAssertNil(TaskDraft.command("Как создать задачу?", now: now))
    XCTAssertNil(TaskDraft.command("В документе есть «создай задачу»", now: now))
  }

  @MainActor func testReviewEditsPersistAndReopeningCannotCreateADuplicate() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = Library(location: url)
    store.create("Бюджет", "")
    let m = store.m
    XCTAssertEqual(m.assignees, ["Я", "Без исполнителя"])
    let source = Minutes(name: "Встреча", text: "Проверить бюджет")
    m.meetings = [source]
    m.attach(Attachment(source))
    m.threads[0].draft = "Создай задачу: Проверить бюджет до 15 марта 2029"
    m.send()
    let reply = try XCTUnwrap(m.threads[0].messages.first)
    XCTAssertEqual(reply.proposedTitle, "Проверить бюджет")
    XCTAssertTrue(m.work.isEmpty)
    m.reviewProposal(reply)
    XCTAssertEqual(m.draftTask, "Проверить бюджет")
    XCTAssertTrue(m.fromAnswer.isEmpty)
    XCTAssertEqual(m.links.map(\.name), ["Встреча"])
    XCTAssertEqual(m.due(for: .draft), "15 марта 2029")
    m.draftTask = "Сверить цифры"
    m.fromAnswer = "Приложить расчёт"
    m.assign(" Ольга  Смирнова  ", to: .draft)
    m.setDue("Завтра", for: .draft, now: sunday)
    let edited = m.displayedAnswer(reply)
    XCTAssertTrue(edited.contains("Сверить цифры") && edited.contains("28 декабря 2026"))
    XCTAssertTrue(edited.contains("Ольга Смирнова"))
    XCTAssertFalse(edited.contains("15 марта"))
    XCTAssertTrue(store.persist())
    store.pending?.cancel()
    let second = Library(location: url)
    let other = second.m
    XCTAssertTrue(other.adding)
    other.reviewProposal(reply)
    XCTAssertEqual(other.draftTask, "Сверить цифры")
    other.create()
    let task = try XCTUnwrap(other.work.first)
    XCTAssertEqual(task.who, "Ольга Смирнова")
    XCTAssertEqual(task.note, "Приложить расчёт")
    XCTAssertEqual(task.origin, reply.id)
    XCTAssertEqual(task.links?.first?.meetingID, source.id)
    XCTAssertEqual(task.due, "28 декабря 2026")
    XCTAssertTrue(second.persist())
    second.pending?.cancel()
    let third = Library(location: url)
    defer { third.pending?.cancel() }
    let restored = third.m
    restored.reviewProposal(reply)
    restored.create()
    XCTAssertEqual(restored.work.count, 1)
    XCTAssertEqual(restored.task.code, "T-1")
    XCTAssertTrue(restored.displayedAnswer(reply).contains("Сверить цифры"))
    XCTAssertFalse(restored.adding)
    restored.newChat()
    restored.openOrigin(reply.id)
    XCTAssertEqual(restored.current, 0)
    restored.eraseChat(0)
    XCTAssertNil(restored.originThread(reply.id))
    XCTAssertEqual(restored.work.count, 1)
  }

  @MainActor func testUnrelatedDraftAndAssigneeSurviveSwitchAndDeletion() {
    let m = Model.empty(name: "Планы")
    m.newTask()
    m.draftTask = "Исходный черновик"
    m.propose("Решили собрать отчёт", [], origin: UUID())
    XCTAssertFalse(m.warning.isEmpty)
    XCTAssertEqual(m.draftTask, "Исходный черновик")
    m.cancelTask()
    let original = UUID()
    m.propose("Из встречи «План»\n\n> Решили проверить цифры.", [], origin: original)
    XCTAssertEqual(m.draftTask, "Проверить цифры")
    m.create()
    m.newTask()
    m.draftTask = "Ещё одна"
    m.create()
    m.assign("Иван", to: .existing(1))
    m.assign("  ", to: .existing(1))
    XCTAssertEqual(m.work[0].who, "Иван")
    m.setDue("В пятницу", for: .existing(1), now: sunday)
    XCTAssertEqual(m.work[0].due, "1 января 2027")
    XCTAssertNil(TaskDeadline.date(m.work[1].due))
    m.eraseTask(1)
    XCTAssertNil(m.taskFrom(original))
    m.setDue("Сегодня", for: .existing(1), now: sunday)
    XCTAssertEqual(m.work.first?.due, "Без срока")
    m.propose("Проверить числа", [], origin: original)
    XCTAssertTrue(m.adding)
  }

  @MainActor func testDayChangeReevaluatesBoardWithoutReopening() {
    let store = Library(location: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    defer { store.pending?.cancel() }
    let item = Work(id: 1, name: "Проверка", due: "27 декабря 2026")
    store.updateDay(sunday)
    XCTAssertFalse(item.isOverdue(on: store.today))
    XCTAssertEqual(TaskDeadline.label(item.due, now: store.today), "Сегодня")
    store.updateDay(sunday.addingTimeInterval(7 * 3600))
    XCTAssertTrue(item.isOverdue(on: store.today))
    XCTAssertNotEqual(TaskDeadline.label(item.due, now: store.today), "Сегодня")
  }

  @MainActor func testMeetingSynonymsAndFollowUpMustNotReadTaskInstead() async throws {
    let m = Model.empty(name: "Бюджет")
    m.work = [Work(id: 1, name: "Поставка", note: "Поставка", prefix: "T")]
    let record = WorkspaceRecording(id: "rec", name: "Обсуждение", date: sunday)
    m.recordingSource = .init(list: { _ in [record] }, transcript: { _, _ in
      [WorkspaceLine(time: "10:03", speaker: "Катя", text: "Решили перенести T-1 на май")]
    })
    for phrase in ["последнем созвоне про T-1", "последней записи про T-1", "последнем совещании про T-1"] {
      m.threads[0].draft = "Что решили на " + phrase + "?"
      m.send()
      if let id = m.responding { await m.answerTasks[id]?.value }
      let last = try XCTUnwrap(m.threads[0].messages.last)
      XCTAssertEqual(last.citations.first?.recordingID, "rec", phrase)
      XCTAssertTrue(last.answer.contains("перенести T-1"), phrase)
    }
    m.threads[0].draft = "Статус T-1?"
    m.send()
    let task = try XCTUnwrap(m.threads[0].messages.last)
    XCTAssertEqual(task.answer.components(separatedBy: "Поставка").count, 2)
    m.threads[0].draft = "А что обсуждали на встрече?"
    m.send()
    if let id = m.responding { await m.answerTasks[id]?.value }
    let last = try XCTUnwrap(m.threads[0].messages.last)
    XCTAssertEqual(last.citations.first?.recordingID, "rec")
    XCTAssertFalse(last.answer.contains("Поставка"))
  }

  func testClearingNameCharacterByCharacterKeepsOriginalNameForAutosave() {
    var edit = TaskTitleEdit()
    var stored = "Итог"
    for value in ["Ито", "Ит", "И", "", " "] { stored = edit.update(value, original: stored) }
    XCTAssertEqual(stored, "Итог")
    XCTAssertEqual(edit.text, " ")
    XCTAssertEqual(edit.update("Срок", original: stored), "Срок")
  }

  @MainActor func testExplicitNumberOverridesOnlyInheritedContext() throws {
    let m = Model.empty(name: "Финансы")
    m.work = [Work(id: 1, name: "Заявка", who: "Алексей", prefix: "T"),
              Work(id: 2, name: "Выплата", who: "Вера", prefix: "T")]
    m.threads[0].draft = "Статус T-1?"
    m.send()
    m.threads[0].draft = "А кто отвечает за Т-2?"
    m.send()
    let reply = try XCTUnwrap(m.threads[0].messages.last)
    XCTAssertTrue(reply.answer.contains("Вера"))
    XCTAssertFalse(reply.answer.contains("Алексей"))
    XCTAssertEqual(reply.citations.compactMap(\.taskID), [2])
    let q = LocalQuestion("Что решили на последней встрече про T-1?")
    XCTAssertNil(m.taskResponse(Turn(id: UUID(), query: q, files: [], targets: [], scope: "Весь проект")))
    m.renameTask(2, to: "   ")
    XCTAssertEqual(m.work[1].name, "Выплата")
    m.renameTask(2, to: "  Платёж  ")
    XCTAssertEqual(m.work[1].name, "Платёж")
  }

  @MainActor func testAssigneeSearchDoesNotMatchOtherPeopleWithTheSameStage() throws {
    let m = Model.empty(name: "Проверки")
    m.work = [
      Work(id: 1, name: "Форма", stage: .doing, who: "Анна Суворова", prefix: "T"),
      Work(id: 2, name: "Отчёт", stage: .doing, who: "Ирина Лукина", prefix: "T")
    ]
    for (name, expected) in [("Анны", [1]), ("Анны Суворовой", [1]), ("Ирины", [2]), ("Ольги", [])] {
      let query = LocalQuestion("Какие задачи сейчас в работе у \(name)?")
      let answer = try XCTUnwrap(m.taskResponse(Turn(id: UUID(), query: query, files: [], targets: [], scope: "Весь проект")))
      XCTAssertEqual(answer.sources.compactMap(\.taskID), expected, name)
      XCTAssertFalse(answer.text.contains("Форма") && answer.text.contains("Отчёт"))
    }
    m.threads[0].draft = "Создай задачу: Проверить регламент до пятницы, исполнитель — Вера Петрова"
    m.send()
    XCTAssertEqual(m.threads[0].title, "Проверить регламент")
    XCTAssertEqual(Conversation.initialTitle("Кто придёт на встречу?"), "Кто придёт на встречу?")
  }

  @MainActor func testShortenedChatTitlesAlwaysSignalOmittedText() {
    let long = "Сверь задачи с договорённостями за последние три встречи и предложи план"
    XCTAssertEqual(Conversation.initialTitle(long), "Сверь задачи с договорённостями за последние три…",
                   "Заголовок потерял признак сокращения на границе слов")
    XCTAssertEqual(Conversation.initialTitle("  Короткий\n вопрос?  "), "Короткий вопрос?")
    XCTAssertEqual(Conversation.initialTitle(String(repeating: "🌍", count: 52)), String(repeating: "🌍", count: 52))
    XCTAssertTrue(Conversation.initialTitle(String(repeating: "🌍", count: 53)).hasSuffix("…"))
  }

  @MainActor func testPlanningQuestionsChangeScopeEvenAfterASpecificTask() throws {
    let m = Model.empty(name: "Закупки")
    let cal = TaskDeadline.calendar
    let now = Date()
    let tomorrow = try XCTUnwrap(cal.date(byAdding: .day, value: 1, to: now))
    let deadline = TaskDeadline.string(tomorrow)
    m.work = [
      Work(id: 1, name: "Текущий договор", who: "Мария", prefix: "T"),
      Work(id: 2, name: "Запросить накладную", stage: .doing, who: "Анна Суворова", due: deadline, prefix: "T"),
      Work(id: 3, name: "Закупить бумагу", who: "Я", due: deadline, prefix: "T"),
    ]
    func ask(_ q: String) throws -> Conversation.Exchange {
      m.threads[0].draft = q
      m.send()
      return try XCTUnwrap(m.threads[0].messages.last)
    }
    _ = try ask("Статус Т-1?")
    let plan = try ask("А что на завтра?")
    XCTAssertTrue(plan.answer.contains("Запросить накладную"))
    XCTAssertTrue(plan.answer.contains("Закупить бумагу"))
    XCTAssertFalse(plan.answer.contains("Текущий договор"))
    _ = try ask("Статус Т-1?")
    for q in ["А что у Анны на \(deadline)?", "Что у Анны Суворовой в работе?", "А что у Анны завтра?"] {
      let reply = try ask(q)
      XCTAssertEqual(reply.citations.compactMap(\.taskID), [2], q)
      XCTAssertFalse(reply.answer.contains("Закупить бумагу"), q)
      XCTAssertFalse(reply.answer.contains("Текущий договор"), q)
    }
    let terse = try ask("А на \(deadline)?")
    XCTAssertEqual(terse.question, "А на \(deadline)?")
    XCTAssertEqual(terse.citations.compactMap(\.taskID), [2])
    XCTAssertFalse(terse.answer.contains("Закупить бумагу"))
    _ = try ask("Задачи у Анны в работе")
    let refine = try ask("А на завтра?")
    XCTAssertEqual(refine.citations.compactMap(\.taskID), [2])
    XCTAssertFalse(refine.answer.contains("Закупить бумагу"))
    _ = try ask("Какие задачи на завтра?")
    let none = try ask("А на послезавтра?")
    XCTAssertTrue(none.answer.contains("задач нет"))
    XCTAssertTrue(none.citations.isEmpty)
    _ = try ask("А что у Анны на послезавтра?")
    let resumed = try ask("А на завтра?")
    XCTAssertEqual(resumed.citations.compactMap(\.taskID), [2])
    XCTAssertFalse(resumed.answer.contains("Закупить бумагу"))
    m.work[1].parts = [.init(name: "Её поручение")]
    m.work[2].parts = [.init(name: "Моё поручение")]
    for q in ["А какие подзадачи у меня на завтра?", "А какие мои подзадачи остались?", "А подзадачи для меня?"] {
      _ = try ask("Статус Т-2?")
      let response = try ask(q)
      XCTAssertEqual(response.citations.compactMap(\.taskID), [3], q)
      XCTAssertFalse(response.answer.contains("Её поручение"), q)
    }
    _ = try ask("Статус Т-2?")
    for q in ["А какие подзадачи по ней нужно закрыть?", "А что осталось сделать по её подзадачам?",
              "А перечисли незавершённые подзадачи этой задачи", "А у неё какие подзадачи?"] {
      let reply = try ask(q)
      XCTAssertEqual(reply.citations.compactMap(\.taskID), [2], q)
      XCTAssertFalse(reply.answer.contains("Моё поручение"), q)
    }
    for q in ["А покажи открытые подзадачи по всем задачам", "А подзадачи во всех задачах?",
              "А перечисли подзадачи всех задач"] {
      _ = try ask("Статус Т-2?")
      let allTasks = try ask(q)
      XCTAssertTrue(allTasks.answer.contains("Моё поручение") && allTasks.answer.contains("Её поручение"), q)
    }
    _ = try ask("Статус Т-2?")
    let later = try ask("А какие подзадачи на послезавтра?")
    XCTAssertTrue(later.citations.isEmpty)
    XCTAssertFalse(later.answer.contains("Её поручение"))
    let unknown = try ask("А что у Бориса на завтра?")
    XCTAssertTrue(unknown.answer.contains("задач нет"))
    XCTAssertTrue(unknown.citations.isEmpty)
    for q in ["Какие открытые задачи указаны в документе?", "Какие из моих задач обсуждали на встрече?",
              "Какие просроченные задачи указаны в файле?", "Какие открытые задачи обсуждали на встрече?"] {
      XCTAssertNil(m.taskResponse(.init(id: UUID(), query: LocalQuestion(q), files: [], targets: [], scope: "Весь проект")), q)
    }
    for q in ["Что у нас в договоре на завтра?", "А что у Анны в отчёте на 18 января?",
              "Что на встрече решили на завтра?", "Что на складе на 18 января?", "Что у нас с ценами на завтра?",
              "Что у нас на странице 18 января?", "Что на завтра указано в документе?",
              "Что было 18 января?", "А что у Анны по версии 2.1?", "Что у Анны по плану поставок на завтра?"] {
      XCTAssertNil(m.taskResponse(.init(id: UUID(), query: LocalQuestion(q), files: [], targets: [], scope: "Весь проект")), q)
    }
    let link = Attachment(m.work[0])
    let attached = try XCTUnwrap(m.taskResponse(.init(id: UUID(), query: LocalQuestion("А что на завтра?"),
      files: [link], targets: [link], scope: "Весь проект")))
    XCTAssertTrue(attached.text.contains("Текущий договор"))
    XCTAssertFalse(attached.text.contains("накладную"))
  }

  @MainActor func testTaskQuestionsTreatDatesAsConditionsInsteadOfLooseKeywords() throws {
    let m = Model.empty(name: "Проверки")
    m.work = [
      Work(id: 1, name: "Контракт", due: "18 декабря 2026", prefix: "T"),
      Work(id: 2, name: "Письмо", who: "Анна Суворова", due: "25 декабря 2026", prefix: "T"),
      Work(id: 3, name: "Сверка", due: "27 декабря 2026", prefix: "T"),
      Work(id: 4, name: "Смета", stage: .doing, who: "Анна Суворова", due: "28 декабря 2026", prefix: "T"),
      Work(id: 5, name: "Показ", due: "29 декабря 2026", prefix: "T"),
      Work(id: 6, name: "Релиз", due: "1 января 2027", prefix: "T"),
      Work(id: 7, name: "Поддержка", due: "3 января 2027", prefix: "T"),
      Work(id: 8, name: "Архив", stage: .done, due: "28 декабря 2026", prefix: "T"),
      Work(id: 9, name: "Оплатить «Завтра»", prefix: "T"),
    ]
    func ask(_ text: String) throws -> LocalAnswer {
      try XCTUnwrap(m.taskResponse(Turn(id: UUID(), query: LocalQuestion(text), files: [], targets: [],
                                         scope: "Весь проект"), now: sunday), text)
    }
    let samples: [(String, [Int])] = [
      ("Какие задачи нужно закрыть до пятницы?", [1, 2, 3, 4, 5, 6]),
      ("Задачи к завтрашнему дню", [1, 2, 3, 4]),
      ("Какие задачи у Анны до завтра?", [2, 4]),
      ("Есть ли у Анны незакрытые задачи?", [2, 4]),
      ("Есть ли у Анны незавершённые задачи?", [2, 4]),
      ("Перечисли все задачи у Анны невыполненные", [2, 4]),
      ("Есть ли у Анны Пак незакрытые задачи?", []),
      ("Какие задачи у Анны нужно сделать до завтра?", [2, 4]),
      ("Какие задачи нужно сделать у Анны до завтра?", [2, 4]),
      ("Какие задачи у Анны надо закрыть к 28 декабря?", [2, 4]),
      ("Какие задачи у Анны Пак на завтра?", []),
      ("какие задачи у анны пак на завтра?", []),
      ("какие задачи у анны ли на завтра?", []),
      ("Задачи для Анны Ли", []),
      ("А что у Анны запланировано на завтра?", [4]),
      ("Что у анны суворовой на 28 декабря?", [4]),
      ("Какие задачи у Анны осталось закрыть до завтра?", [2, 4]),
      ("Какие задачи есть у Анны сегодня?", []),
      ("Какие задачи у Анны ещё не выполнены?", [2, 4]),
      ("Что у Анны в работе?", [4]),
      ("Что у меня на послезавтра?", [5]),
      ("А что у Анны на 28 декабря?", [4]),
      ("Что у меня на 1 января?", [6]),
      ("Что у Анны Суворовой на этой неделе?", [2]),
      ("А что запланировано на следующие выходные?", [7]),
      ("А что у нас с 28 по 29 декабря?", [4, 5]),
      ("Что мне нужно сделать завтра?", []),
      ("Что надо сделать до завтра?", [1, 2, 3, 4]),
      ("Что на следующий месяц?", [6, 7]),
      ("Что у нас через 3 дня?", []),
      ("Какие задачи у Анны Петровой на 28 декабря?", []),
      ("Что у анны петровой на 28 декабря?", []),
      ("Задачи у Анны Суворовой на 28 декабря", [4]),
      ("Какие задачи до следующей пятницы?", [1, 2, 3, 4, 5, 6]),
      ("Какие задачи после следующей пятницы?", [7]),
      ("Задачи с этого воскресенья по следующую пятницу", [3, 4, 5, 6]),
      ("Задачи с 29 декабря до следующей пятницы", [5, 6]),
      ("А что через неделю?", [7]),
      ("Что нужно закрыть к завтрашнему дню?", [1, 2, 3, 4]),
      ("А что на 01.01.2027?", [6]),
      ("Мои задачи через 2 дня", [5]),
      ("Задачи через неделю", [7]),
      ("Задачи через две недели", []),
      ("Задачи на этой неделе", [2, 3]),
      ("Задачи на прошлой неделе", [1]),
      ("Задачи на следующей неделе", [4, 5, 6, 7]),
      ("Какие задачи на 28 декабря 2026 в работе?", [4]),
      ("Какие задачи с 28 декабря 2026 по 1 января 2027?", [4, 5, 6]),
      ("Мои задачи с сегодня по послезавтра", [3, 5]),
      ("Задачи с 29.12 по 01.01", [5, 6]),
      ("Все задачи с 28 по 29 декабря", [4, 5, 8]),
      ("Какие задачи закрыты к 28.12.2026?", [8]),
      ("Какие задачи ещё не готовы на завтра?", [4]),
      ("Все незакрытые задачи на завтра", [4]),
      ("Все задачи без срока", [9]),
      ("Найди задачи со словом «Завтра»", [9]),
      ("Задачи до 28.12.2026 у Анны Суворовой", [2, 4]),
      ("Какие задачи для Михаила?", []),
      ("Задачи на выходных", [3]),
      ("Задачи на следующих выходных", [7]),
      ("Задачи до конца недели", [1, 2, 3]),
      ("Все задачи, которые нужно закрыть до пятницы", [1, 2, 3, 4, 5, 6]),
      ("Покажи открытые задачи на следующий месяц", [6, 7]),
      ("Что нужно сделать до завтра?", [1, 2, 3, 4]),
      ("Задачи без дедлайна", [9]),
      ("До 29.12.2026 какие у меня задачи?", [1, 3, 5]),
      ("Что по моим задачам на завтра?", []),
      ("Какие задачи на 2027-01-03?", [7]),
      ("Задачи на ближайшие 3 дня", [3, 4, 5]),
      ("Покажи задачи на следующую пятницу", [6]),
      ("Задачи на январь 2027 года", [6, 7]),
      ("Какие задачи на 1 января?", [6]),
      ("Что осталось сделать по задаче «Поддержка»?", [7]),
      ("Задачи на декабрь 2026", [1, 2, 3, 4, 5]),
      ("Мои задачи после 29 декабря", [6, 7]),
    ]
    for (text, expected) in samples {
      let answer = try ask(text)
      let actual = m.work.filter { answer.text.contains("**\($0.code)**") }.map(\.id)
      XCTAssertEqual(actual, expected, text)
    }
    for invalid in ["Задачи на 2027-02-31", "Задачи с 31 по 5 января", "Задачи на 31 апреля 2027", "Задачи на 29.02.2027", "Задачи с 30.12.2026 до 28.12.2026"] {
      let answer = try ask(invalid)
      XCTAssertTrue(answer.sources.isEmpty && answer.text.lowercased().contains("дат"), invalid)
    }
  }

  @MainActor func testSubtaskProgressIncludesTheRequestedItemsAndKeepsItsProject() throws {
    let m = Model.empty(name: "Доставка")
    m.work = [
      Work(id: 1, name: "Сверить план", parts: [
        .init(name: "Подписать накладную", done: true), .init(name: "Передать курьеру")
      ], prefix: "T"),
      Work(id: 2, name: "Оплатить", prefix: "T")
    ]
    func ask(_ text: String, attached: Bool = false) throws -> LocalAnswer {
      let targets = attached ? [Attachment(m.work[0])] : []
      return try XCTUnwrap(m.taskResponse(Turn(id: UUID(), query: LocalQuestion(text), files: targets,
                                                targets: targets, scope: "Весь проект")))
    }
    for text in ["Что осталось сделать по Т-1?", "Какие подзадачи у T-1 ещё не закрыты?"] {
      let result = try ask(text)
      XCTAssertTrue(result.text.contains("Передать курьеру"))
      XCTAssertFalse(result.text.contains("Подписать накладную"))
      XCTAssertEqual(result.sources.compactMap(\.taskID), [1])
    }
    let done = try ask("Какие подзадачи уже готовы?", attached: true)
    XCTAssertTrue(done.text.contains("Подписать накладную"))
    XCTAssertFalse(done.text.contains("Передать курьеру"))
    XCTAssertTrue(done.sources.isEmpty)
    let all = try ask("Покажи подзадачи T-1")
    XCTAssertTrue(all.text.contains("Подписать накладную") && all.text.contains("Передать курьеру"))
    XCTAssertTrue(try ask("Подзадачи Т-2?").text.contains("Подзадач нет"))
    m.threads[0].draft = "Статус Т-1?"
    m.send()
    m.threads[0].draft = "А какие подзадачи остались?"
    m.send()
    let followUp = try XCTUnwrap(m.threads[0].messages.last)
    XCTAssertTrue(followUp.answer.contains("Передать курьеру"))
    XCTAssertEqual(followUp.citations.compactMap(\.taskID), [1])
  }

  @MainActor func testTaskSearchUsesRealDeadlinesScopeAndOwner() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = Library(location: url)
    defer { store.pending?.cancel(); try? FileManager.default.removeItem(at: url) }
    store.create("Смета", "")
    let a = store.m
    a.work = [
      Work(id: 1, name: "Проверить контракт", who: "Ольга", due: "25 декабря 2026", prefix: "T"),
      Work(id: 2, name: "Дизайн", who: "Нина", due: "28 декабря 2026", prefix: "T"),
      Work(id: 3, name: "Съёмки", due: "27 декабря 2026", prefix: "T"),
      Work(id: 4, name: "Бюджет", stage: .done, due: "22 декабря 2026", prefix: "T"),
    ]
    store.create("Студия", "")
    let b = store.m
    b.work = [Work(id: 1, name: "Новый ролик", prefix: "T")]
    func ask(_ q: String, group: Bool = false) -> LocalAnswer? {
      a.taskResponse(Turn(id: UUID(), query: LocalQuestion(q), files: [], targets: [],
                           scope: group ? "Все проекты" : "Весь проект"), now: sunday)
    }
    XCTAssertTrue(try XCTUnwrap(ask("Какие задачи просрочены?")).text.contains("Проверить контракт"))
    XCTAssertFalse(try XCTUnwrap(ask("Какие задачи просрочены?")).text.contains("Бюджет"))
    XCTAssertTrue(try XCTUnwrap(ask("Что у меня на сегодня?")).text.contains("Съёмки"))
    XCTAssertTrue(try XCTUnwrap(ask("Задачи на завтра")).text.contains("Дизайн"))
    XCTAssertFalse(try XCTUnwrap(ask("Мои задачи на завтра")).text.contains("Дизайн"))
    XCTAssertTrue(try XCTUnwrap(ask("Что на следующей неделе по задачам?")).text.contains("Дизайн"))
    XCTAssertFalse(try XCTUnwrap(ask("Задачи без срока")).text.contains("Съёмки"))
    XCTAssertNil(ask("Какие задачи обсуждали на встрече?"))
    let selected = try XCTUnwrap(ask("Статус T-1?", group: true))
    XCTAssertTrue(selected.text.contains("Проверить контракт"))
    XCTAssertTrue(selected.text.contains("Студия"))
    XCTAssertFalse(selected.text.contains("ML-24"))
    XCTAssertEqual(selected.sources.count, 2)
    let routed = try XCTUnwrap(selected.sources.first(where: { $0.ownerID == b.uid }))
    a.attach(Attachment(a.work[0]))
    a.attach(routed)
    XCTAssertEqual(a.threads[0].attachments.count, 2)
    a.eraseTask(1)
    XCTAssertEqual(a.threads[0].attachments, [routed])
    a.view(routed)
    XCTAssertTrue(store.m === b)
    XCTAssertEqual(b.task.name, "Новый ролик")
  }
}
