import XCTest

/// The production workspace, real SQLite and transcripts, isolated in a new
/// test domain per test. The second launch must read the first launch's state.
final class E11UnifiedWorkspaceTests: GolosUITestCase {
    private let runID = "e11-" + String(UUID().uuidString.prefix(24))
    override var scenarioID: String { runID }
    override var isFreshLaunch: Bool { false }
    override var seed: String? { "workspace" }

    private func start(seed: String? = nil) -> XCUIApplication {
        continueAfterFailure = false
        let app = makeApp()
        if let seed { app.launchEnvironment["GOLOS_MEET_UI_E2E_SEED"] = seed }
        app.launchEnvironment["GOLOS_UNIFIED_UI"] = "1"
        app.launchEnvironment["GOLOS_UI_RUNNER"] = "1"
        app.launch()
        addTeardownBlock { app.terminate() }
        expect(app.buttons, "Атлас")
        expect(app.buttons, "Берег")
        return app
    }

    @discardableResult private func expect(_ query: XCUIElementQuery, _ title: String,
                                           file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let hit = query[title].firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 12), "Нет элемента «\(title)»", file: file, line: line)
        return hit
    }

    private func contains(_ query: XCUIElementQuery, _ part: String) -> XCUIElement {
        query.matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@",
                                  part, part, part)).firstMatch
    }

    // SwiftUI can combine neighbouring labels into one AXStaticText.
    private func expectText(_ app: XCUIApplication, _ text: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(contains(app.staticTexts, text).waitForExistence(timeout: 12),
                      "Не найден текст «\(text)»", file: file, line: line)
    }

    /// Keep only the seeded app window in the result bundle. Never capture the desktop.
    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testAutomationPreviewRunPauseAndDisableSurviveNavigationAndRestart() {
        let app = start(seed: "workspace-agent")
        expect(app.buttons, "Атлас").click()
        chooseCommand(app, "Проект", "Настройки")
        expect(app.buttons, "Автоматизации").click()
        expect(app.buttons, "automation.meeting.preview").click()
        expectText(app, "Пример на текущих данных")
        expectText(app, "1 поручение без задач")
        XCTAssertFalse(app.buttons["automation.meeting.run"].exists)
        capture(app, "Сценарий до включения")
        expect(app.buttons, "automation.meeting.enable").click()
        expect(app.buttons, "automation.meeting.run").click()
        expect(app.buttons, "К сценариям")
        expectText(app, "Ход проверки")
        expectText(app, "Нужно подтверждение")
        expectText(app, "Согласовать релиз")
        XCTAssertTrue(contains(app.buttons, "Релиз · 01:25").waitForExistence(timeout: 8))
        expect(app.buttons, "automation.approve")
        XCTAssertFalse(contains(app.staticTexts, "Нет задачи · Обновить баннер").exists)
        XCTAssertFalse(contains(app.buttons, "Создана задача").exists)
        capture(app, "Проверка встречи до подтверждения")
        expect(app.buttons, "К сценариям").click()
        expect(app.buttons, "automation.meeting.pause").click()
        expectText(app, "На паузе")
        expect(app.buttons, "Возобновить")
        XCTAssertFalse(app.buttons["automation.meeting.run"].exists)
        app.terminate()
        app.launch()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Задачи проекта, Открыто 0")
        chooseCommand(app, "Проект", "Настройки")
        expect(app.buttons, "Автоматизации").click()
        expectText(app, "На паузе")
        expect(app.buttons, "Возобновить")
        capture(app, "Пауза и журнал после перезапуска")
        expect(app.buttons, "automation.result").click()
        expectText(app, "Сценарий на паузе")
        XCTAssertFalse(app.buttons["automation.approve"].exists)
        expect(app.buttons, "К сценариям").click()
        expect(app.buttons, "automation.meeting.pause").click()
        expect(app.buttons, "automation.meeting.run")
        expect(app.buttons, "automation.result").click()
        expectText(app, "Согласовать релиз")
        expect(app.buttons, "automation.approve").click()
        expect(app.buttons, "Создана задача T-1")
        expectText(app, "Создано задач — 1")
        XCTAssertFalse(app.buttons["automation.approve"].exists)
        capture(app, "Подтверждение и созданная задача")
        expect(app.buttons, "К сценариям").click()
        expect(app.buttons, "automation.meeting.run").click()
        expect(app.buttons, "Создана задача T-1")
        XCTAssertFalse(app.buttons["automation.approve"].exists)
        expect(app.buttons, "К сценариям").click()
        expect(app.buttons, "automation.meeting.stop").click()
        expect(app.buttons, "automation.meeting.disable").click()
        expect(app.buttons, "automation.meeting.preview")
        XCTAssertFalse(app.buttons["automation.meeting.run"].exists)
        expect(app.buttons, "Вернуться в приложение").click()
        expect(app.buttons, "Задачи проекта, Открыто 1")
        expect(app.buttons, "Согласовать релиз")
        expect(app.buttons, "Берег").click()
        chooseCommand(app, "Проект", "Настройки")
        expect(app.buttons, "Автоматизации").click()
        expect(app.buttons, "automation.meeting.preview")
        XCTAssertFalse(app.buttons["automation.result"].exists)
    }

    func testConstanceConnectionFormHasNoInitialSecretAndRequiresCredentials() {
        let app = start()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Задачи проекта, Открыто 0").click()
        expect(app.buttons, "Подключить Constance").click()
        expectText(app, "Адрес Constance")
        let find = expect(app.buttons, "Найти доски")
        XCTAssertFalse(find.isEnabled)
        let address = expect(app.textFields, "constance.address")
        let secret = expect(app.secureTextFields, "constance.secret")
        expectText(app, "Атлас")
        address.click()
        address.typeText("https://constance.test")
        XCTAssertFalse(find.isEnabled, "Одного адреса недостаточно")
        capture(app, "Подключение доски к проекту без ключа")
        secret.click()
        secret.typeText("fixture-only")
        XCTAssertTrue(find.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        address.click()
        address.typeKey("a", modifierFlags: .command)
        address.typeText("https://second.test")
        XCTAssertTrue(find.wait(for: \.isEnabled, toEqual: false, timeout: 5), "Старый ключ нельзя передавать другому серверу")
        // No request is sent from the credential-entry test.
        expect(app.buttons, "Свернуть").click()
        XCTAssertTrue(find.waitForNonExistence(timeout: 5))
        expect(app.buttons, "Вернуться в приложение").click()
        expect(app.buttons, "Задачи проекта, Открыто 0")
    }

    func testAttachmentHoverAndMenuFitAboveTheComposerAndDismiss() {
        let app = start()
        let attach = expect(app.buttons, "Прикрепить к сообщению")
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        let hint = contains(app.staticTexts, "Прикрепить к сообщению")
        attach.hover()
        XCTAssertTrue(hint.waitForExistence(timeout: 4))
        let window = app.windows.firstMatch.frame
        capture(app, "Подсказка над полем сообщения")
        XCTAssertTrue(window.contains(hint.frame))
        XCTAssertLessThan(hint.frame.maxY, prompt.frame.minY)
        attach.click()
        let files = expect(app.buttons, "Файлы")
        let material = expect(app.buttons, "Выбрать материал")
        let sources = expect(app.buttons, "Добавить в источники")
        XCTAssertTrue(hint.waitForNonExistence(timeout: 4))
        for item in [files, material, sources] {
            XCTAssertTrue(item.isHittable)
            XCTAssertTrue(window.contains(item.frame))
        }
        XCTAssertLessThan(files.frame.maxY, material.frame.minY)
        XCTAssertLessThan(material.frame.maxY, sources.frame.minY)
        XCTAssertLessThan(sources.frame.maxY, prompt.frame.minY)
        capture(app, "Файлы сообщения и источники проекта")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(sources.waitForNonExistence(timeout: 4))
        XCTAssertTrue(attach.isHittable)
        XCTAssertTrue(prompt.isHittable)
    }

    func testClosingLastWindowKeepsMenuBarCommandsAndUnsentDraft() {
        let app = start()
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        let draft = "Вернуться через меню"
        prompt.click()
        prompt.typeText(draft)
        chooseCommand(app, "Окно", "Закрыть")
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        XCTAssertNotEqual(app.state, .notRunning)
        chooseCommand(app, "Диктовка", "Проекты и чаты")
        XCTAssertTrue(contains(app.textFields, draft).waitForExistence(timeout: 8))
        XCTAssertEqual(app.windows.count, 1)
    }

    func testQuitAfterTypingRestoresUnsentDraftInSameProject() {
        let app = start()
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        let draft = "Черновик перед выходом"
        prompt.click()
        prompt.typeText(draft)
        // Use the real quit command. A synchronous WorkspaceDurabilityTests
        // case separately verifies the interval before autosave can run.
        chooseCommand(app, "Голос", "Завершить Голос")
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        app.launch()
        XCTAssertTrue(contains(app.textFields, draft).waitForExistence(timeout: 10))
        expect(app.buttons, "Берег").click()
        expect(app.textFields, "Спроси Голос о проекте")
        XCTAssertFalse(contains(app.textFields, draft).exists)
        expect(app.buttons, "Атлас").click()
        XCTAssertTrue(contains(app.textFields, draft).waitForExistence(timeout: 5))
    }

    func testExpandedPreviewKeepsTheLocalFallbackVisibleAboveTheComposer() {
        let app = start()
        let question = "Сколько стоит партия Сапфир?"
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        for index in 0..<5 {
            prompt.click()
            prompt.typeText(question)
            prompt.typeKey(.return, modifierFlags: [])
            let quotation = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", "Условия", "Условия")).element(boundBy: index)
            XCTAssertTrue(quotation.waitForExistence(timeout: 8))
            XCTAssertTrue(expect(app.buttons, "Как ответить").isHittable)
            XCTAssertTrue(app.buttons["Остановить"].firstMatch.waitForNonExistence(timeout: 8))
        }
        expect(app.buttons, "Как ответить").click()
        expect(app.buttons, "По материалам").click()
        prompt.click()
        prompt.typeText(question)
        prompt.typeKey(.return, modifierFlags: [])
        expect(app.buttons, "Показать фрагменты").click()
        expect(app.buttons, "Скрыть фрагменты")
        let local = expect(app.buttons, "Искать на Mac")
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            local.isHittable && local.frame.maxY < prompt.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["Отправить в OpenRouter"].firstMatch.exists)
        capture(app, "Просмотр перед отправкой и локальный поиск")
        local.click()
        XCTAssertTrue(local.waitForNonExistence(timeout: 8))
    }

    func testDiscussingADocumentRemovesTheIncompatibleDirectOptionUntilDetached() {
        let app = start()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Как ответить").click()
        expect(app.buttons, "Только мой вопрос").click()
        expect(app.textFields, "Задай вопрос без материалов")
        expect(app.buttons, "Источники").click()
        let source = contains(app.buttons, "Условия.txt")
        XCTAssertTrue(source.waitForExistence(timeout: 8))
        source.click()
        expect(app.buttons, "Обсудить в чате").click()
        expect(app.textFields, "Спроси Голос о проекте")
        let detach = expect(app.buttons, "Убрать вложение")
        expect(app.buttons, "Как ответить").click()
        expect(app.buttons, "По материалам")
        XCTAssertFalse(app.buttons["Только мой вопрос"].firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        detach.click()
        expect(app.buttons, "Как ответить").click()
        expect(app.buttons, "Только мой вопрос")
    }

    func testLocalDataAndReplyMenuDismissThroughTheSameEscapeHandler() {
        let app = start()
        expect(app.buttons, "На этом Mac").click()
        let storage = expect(app.buttons, "Хранилище")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(storage.waitForNonExistence(timeout: 4))
        expect(app.buttons, "Как ответить").click()
        expect(app.buttons, "По материалам")
        XCTAssertFalse(storage.exists)
        app.typeKey(.escape, modifierFlags: [])
        expect(app.buttons, "На этом Mac").click()
        expect(app.buttons, "Конфиденциальность").click()
        expect(app.buttons, "Вернуться в приложение").click()
        expect(app.buttons, "Атлас")
    }

    func testEscapeAfterInvalidDictationKeyKeepsSettingsOpenUntilTheSecondEscape() {
        let app = start()
        chooseCommand(app, "Проект", "Настройки")
        expect(app.buttons, "Сочетания клавиш").click()
        expect(app.buttons, "Клавиша диктовки").click()
        expect(app.buttons, "⌃ слева").click()
        expect(app.buttons, "Нажать клавишу").click()
        expect(app.buttons, "Отмена")
        app.typeKey("a", modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        expect(app.buttons, "Нажать клавишу")
        XCTAssertFalse(app.buttons["Отмена"].exists)
        app.typeKey(.escape, modifierFlags: [])
        expect(app.buttons, "Атлас")
    }

    func testReturnOpensTheCurrentAsyncPaletteHitOnTheFirstPress() {
        let app = start()
        chooseCommand(app, "Проект", "Поиск")
        let query = expect(app.textFields, "Поиск по проекту")
        query.click()
        query.typeText("4700")
        XCTAssertTrue(contains(app.buttons, "Сапфир стоит 4700").waitForExistence(timeout: 10))
        query.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(query.waitForNonExistence(timeout: 3))
        XCTAssertTrue(contains(app.staticTexts, "4700 рублей").waitForExistence(timeout: 5))
        XCTAssertFalse(contains(app.staticTexts, "3600 рублей").exists)
        capture(app, "Первый результат поиска по проекту")
    }

    func testLongTranscriptLinkScrollsToTheCitedUtteranceInAnOlderMeeting() {
        let app = start(seed: "workspace-long")
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        prompt.click()
        prompt.typeText("Найди «кварцевый зонд»")
        prompt.typeKey(.return, modifierFlags: [])
        let citation = contains(app.buttons, "Большая проверка · 2:09:54")
        XCTAssertTrue(citation.waitForExistence(timeout: 20))
        citation.click()
        let time = contains(app.staticTexts, "2:09:54 · участники")
        XCTAssertTrue(time.waitForExistence(timeout: 10))
        XCTAssertTrue(time.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.buttons["Слушать с 2:09:54"].exists)
        capture(app, "Цитата в длинной расшифровке")
    }

    func testCitedAudioFollowsTheCueAndDoesNotFollowAnIdenticallyNamedMeeting() {
        let app = start()
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        prompt.click()
        prompt.typeText("Что решили на встрече «Итоги пилота»?")
        prompt.typeKey(.return, modifierFlags: [])
        let citation = contains(app.buttons, "Итоги пилота · 01:08")
        XCTAssertTrue(citation.waitForExistence(timeout: 12))
        citation.click()
        expect(app.buttons, "Слушать с 01:08").click()
        expect(app.buttons, "Пауза").click()
        expect(app.buttons, "Воспроизвести запись")
        XCTAssertTrue(contains(app.staticTexts, "02:20").exists)
        capture(app, "Аудио на паузе у цитаты")
        expect(app.buttons, "Слушать с 00:08").click()
        expect(app.buttons, "Пауза")
        expect(app.buttons, "Скрыть правую панель").click()
        expect(app.buttons, "Показать правую панель").click()
        expect(app.buttons, "Слушать с 01:44")
        XCTAssertFalse(app.buttons["Закрыть плеер"].exists)
        expect(app.buttons, "Берег").click()
        expect(app.buttons, "Встречи").click()
        let meeting = contains(app.buttons, "Итоги пилота")
        XCTAssertTrue(meeting.waitForExistence(timeout: 8))
        meeting.click()
        XCTAssertTrue(contains(app.staticTexts, "западный причал").waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Слушать с 01:08"].exists)
        XCTAssertFalse(app.buttons["Воспроизвести запись"].exists)
    }

    private func openPilotMeeting(_ app: XCUIApplication) {
        // The row also announces the time, duration and processing status.
        let meeting = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Итоги пилота, ")).firstMatch
        XCTAssertTrue(meeting.waitForExistence(timeout: 8))
        meeting.click()
    }

    func testMeetingCreatesOneLinkedTaskAndIncomingTranscriptResolvesItsProject() {
        let app = start()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Встречи").click()
        openPilotMeeting(app)
        expect(app.buttons, "Создать задачу").click()
        XCTAssertTrue(contains(app.textFields, "Назначить приёмку образцов").waitForExistence(timeout: 8))
        XCTAssertEqual(expect(app.buttons, "Исполнитель").value as? String, "Мария")
        expect(app.buttons, "Создать").click()
        expect(app.buttons, "Назначить приёмку образцов")
        expect(app.buttons, "Задачи проекта, Открыто 1")
        expect(app.buttons, "Встречи").click()
        openPilotMeeting(app)
        expect(app.buttons, "Открыть T-1").click()
        expect(app.buttons, "Задачи проекта, Открыто 1")

        app.terminate()
        app.launchEnvironment["GOLOS_MEET_UI_E2E_SEED"] = "workspace-ready"
        app.launchEnvironment["GOLOS_UI_COMPACT"] = "1"
        app.launch()
        expect(app.buttons, "Берег").click()
        XCTAssertLessThanOrEqual(app.windows.firstMatch.frame.width, 1121)
        expect(app.buttons, "Задачи проекта, Открыто 0")
        expect(app.buttons, "Входящие, 1").click()
        XCTAssertTrue(contains(app.staticTexts, "Проверка поставки").waitForExistence(timeout: 8))
        let discuss = expect(app.buttons, "Обсудить")
        XCTAssertTrue(discuss.isHittable)
        discuss.click()
        expect(app.buttons, "Входящие")
        expect(app.buttons, "Проверка поставки, Встреча")
        capture(app, "Обсуждение из входящих")
        expect(app.buttons, "Задачи проекта, Открыто 1")
        expect(app.buttons, "Назначить приёмку образцов")
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        prompt.click()
        prompt.typeText("Что решили по поставке?")
        prompt.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(contains(app.staticTexts, "отправить образец в среду").waitForExistence(timeout: 12))
        XCTAssertTrue(contains(app.staticTexts, "не подтверждена").waitForExistence(timeout: 8))
        let previous = contains(app.buttons, "Проверка поставки · 00:08")
        XCTAssertTrue(previous.waitForExistence(timeout: 8))
        let quote = contains(app.buttons, "Проверка поставки · 01:08")
        XCTAssertTrue(quote.waitForExistence(timeout: 8))
        quote.click()
        XCTAssertTrue(contains(app.staticTexts, "Обсудили варианты поставки").waitForExistence(timeout: 8))
        let landmarks = app.descendants(matching: .any)
        let second = contains(landmarks, "Цитата из встречи, 01:08")
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        capture(app, "Ссылка на решение")
        previous.click()
        XCTAssertTrue(contains(landmarks, "Цитата из встречи, 00:08").waitForExistence(timeout: 8))
        XCTAssertFalse(second.exists)
        capture(app, "Ссылка на тему обсуждения")
        XCTAssertTrue(contains(app.staticTexts, "Мария подготовит документы").waitForExistence(timeout: 8))
        XCTAssertFalse(contains(app.staticTexts, "фиолетовый образец").exists)
        XCTAssertFalse(contains(app.staticTexts, "западный причал").exists)
    }

    func testAgentPlanRequiresConfirmationAndCannotDuplicateTasksAfterRelaunch() {
        let app = start(seed: "workspace-agent")
        expect(app.buttons, "Атлас").click()
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        func compare() {
            prompt.click()
            prompt.typeText("Сверь задачи с договорённостями за последние три встречи и предложи план")
            prompt.typeKey(.return, modifierFlags: [])
        }
        compare()
        let apply = expect(app.buttons, "agent.apply")
        expect(app.buttons, "Задачи проекта, Открыто 0")
        XCTAssertEqual(apply.label, "Создать задачи · 3")
        XCTAssertTrue(apply.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.windows.firstMatch.frame.contains(apply.frame))
        capture(app, "Три поручения до подтверждения")
        expect(app.buttons, "Отмена").click()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
        expect(app.buttons, "Задачи проекта, Открыто 0")
        compare()
        let again = expect(app.buttons, "agent.apply")
        XCTAssertTrue(again.wait(for: \.isHittable, toEqual: true, timeout: 5))
        again.click()
        expect(app.buttons, "Задачи проекта, Открыто 3")
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launch()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Задачи проекта, Открыто 3")
        compare()
        XCTAssertTrue(contains(app.staticTexts, "Уже в задачах").waitForExistence(timeout: 12))
        XCTAssertFalse(apply.exists)
        expect(app.buttons, "Берег").click()
        expect(app.buttons, "Задачи проекта, Открыто 0")
        XCTAssertFalse(contains(app.buttons, "Проверить данные").exists)
    }

    func testOnlyActualEditsCreateMemoryHistoryAndFirstInboxLinkSurvivesTheEdit() {
        let app = start(seed: "workspace-agent")
        let prompt = expect(app.textFields, "Спроси Голос о проекте")
        prompt.click()
        prompt.typeText("Найди по фразе «Сапфир»")
        prompt.typeKey(.return, modifierFlags: [])
        expectText(app, "Партия Сапфир стоит 4700 рублей")
        expect(app.buttons, "Сохранить в памяти проекта").click()
        expect(app.buttons, "memory.note.save").click()
        expect(app.buttons, "memory.note.open").click()
        expectText(app, "Версия 1")
        expect(app.buttons, "Изменить").click()
        let prepare = expect(app.buttons, "memory.edit.prepare")
        XCTAssertFalse(prepare.isEnabled)
        let field = expect(app.textFields, "memory.edit.text")
        field.click()
        field.typeKey("a", modifierFlags: .command)
        let correction = "4700 рублей за партию Сапфир. Приёмка у производителя."
        field.typeText(correction)
        XCTAssertTrue(prepare.isEnabled)
        prepare.click()
        expect(app.buttons, "memory.edit.back").click()
        app.typeKey(.escape, modifierFlags: [])
        expect(app.buttons, "Меню проекта").click()
        expect(app.buttons, "Память проекта").click()
        XCTAssertEqual(expect(app.textFields, "memory.edit.text").value as? String, correction)
        expect(app.buttons, "memory.edit.prepare").click()
        expectText(app, "Проверка на производстве")
        expectText(app, correction)
        capture(app, "Правка в памяти после выхода и возврата")
        expect(app.buttons, "memory.edit.commit").click()
        expectText(app, "Изменение сохранено")
        expect(app.buttons, "История").click()
        expectText(app, "Версия 1")
        expectText(app, "Версия 2")
        XCTAssertFalse(contains(app.staticTexts, "Версия 3").exists)
        expect(app.buttons, "К чату").click()
        expect(app.buttons, "Берег").click()
        let other = expect(app.textFields, "Спроси Голос о проекте")
        other.click()
        other.typeText("Что в памяти проекта?")
        other.typeKey(.return, modifierFlags: [])
        expectText(app, "В памяти проекта пока нет записей")
        XCTAssertFalse(contains(app.staticTexts, "4700 рублей").exists)
        contains(app.buttons, "Входящие").click()
        let quote = contains(app.buttons, "Итоги пилота · 01:08")
        XCTAssertTrue(quote.waitForExistence(timeout: 12))
        quote.click()
        let landmarks = app.descendants(matching: .any)
        XCTAssertTrue(contains(landmarks, "Цитата из встречи, 01:08").waitForExistence(timeout: 12))
        expectText(app, "фиолетовый образец")
        XCTAssertFalse(contains(app.staticTexts, "Данные изменились").exists)
        capture(app, "Переход из входящих к точной реплике после изменения памяти")
    }

    func testSourceSearchQuotesCurrentTextAndDoesNotMatchAPreviousVersion() {
        let app = start()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Источники").click()
        let search = expect(app.textFields, "Поиск по названию и тексту источников")
        search.click()
        search.typeText("3600 рублей")
        XCTAssertTrue(contains(app.staticTexts, "Ничего не найдено").waitForExistence(timeout: 8))
        XCTAssertFalse(contains(app.buttons, "Условия.txt").exists)
        expect(app.buttons, "Сбросить поиск").click()
        search.click()
        search.typeText("4700")
        let hit = contains(app.buttons, "4700 рублей")
        XCTAssertTrue(hit.waitForExistence(timeout: 8))
        hit.click()
        XCTAssertTrue(contains(app.staticTexts, "4700 рублей").waitForExistence(timeout: 8))
        expect(app.buttons, "Обсудить в чате")
        expect(app.buttons, "К результатам поиска").click()
        XCTAssertTrue(hit.waitForExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "4700")
    }

    func testVersionAndSelectionSurviveSettingsWithoutOfferingAnObsoleteVersionToChat() {
        let app = start()
        expect(app.buttons, "Атлас").click()
        expect(app.buttons, "Источники").click()
        let item = contains(app.buttons, "Условия.txt")
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        item.click()
        XCTAssertTrue(contains(app.staticTexts, "4700 рублей").waitForExistence(timeout: 8))
        expect(app.buttons, "Обсудить в чате")
        let version = expect(app.buttons, "Просмотр версии")
        XCTAssertTrue((version.value as? String)?.contains("текущая") == true)
        version.click()
        let previous = contains(app.buttons, "Версия 1")
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        previous.click()
        XCTAssertTrue(contains(app.staticTexts, "3600 рублей").waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Обсудить в чате"].firstMatch.exists)
        contains(app.buttons, "Настройки").click()
        expect(app.buttons, "Вернуться в приложение").click()
        XCTAssertTrue(contains(app.staticTexts, "3600 рублей").waitForExistence(timeout: 8))
        XCTAssertFalse(contains(app.staticTexts, "4700 рублей").exists)
        XCTAssertFalse(app.buttons["Обсудить в чате"].firstMatch.exists)
        capture(app, "Прошлая версия документа")
    }
}
