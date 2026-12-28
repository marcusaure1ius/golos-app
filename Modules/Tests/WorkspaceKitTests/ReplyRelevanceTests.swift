import XCTest
@testable import WorkspaceKit

final class ReplyRelevanceTests: XCTestCase {
  private func matches(_ question: String, docs: [String], meetings: [String]) -> [String] {
    let corpus = docs.map { Evidence(link: Attachment(.doc), title: "Регламент", text: $0) }
      + meetings.map { Evidence(link: Attachment(.meeting), title: "Стенограмма", text: $0) }
    return LocalAnswerEngine.rank(LocalQuestion(question), items: corpus, limit: 5).map(\.body)
  }

  func testActionAndObjectComeFromTheSameSentence() {
    let tasks = ["До среды Полина проверит упаковку.", "Антон проверит расчёт на выборке.",
                 "В четверг Виктор отвезёт коробки в мастерскую."]
    let notes = ["Решили проверить фиолетовый образец на участке семь."]
    for question in ["Кто должен проверить упаковку и когда?", "Кто проверит упаковку?",
                     "Когда Полина проверит упаковку?"] {
      XCTAssertEqual(matches(question, docs: tasks, meetings: notes), [tasks[0]], question)
    }
    for question in ["Кто проверит пломбу?", "Кто проверит красную упаковку?", "Когда Антон проверит упаковку?",
                     "Кто отвезёт пломбы?", "Кто проверит упаковку к пятнице?"] {
      XCTAssertEqual(matches(question, docs: tasks, meetings: notes), [], question)
    }
    XCTAssertEqual(matches("Кто проверит расчёт на выборке?", docs: tasks, meetings: notes), [tasks[1]])
    XCTAssertEqual(matches("Когда Виктор отвезёт коробки?", docs: tasks, meetings: notes), [tasks[2]])
    XCTAssertTrue(matches("Кто проверит упаковку?", docs: ["Антон проверит отчёт. Упаковку отвезёт Виктор."], meetings: []).isEmpty)
  }

  func testFutureActionCanBeSpokenByThePersonWhoWillDoIt() {
    let recording = "Антон — Я обновлю схему и к пятнице проверю расчёт на выборке."
    let other = "Инна — Я проверю упаковку."
    let unassigned = "Решили проверить расчёт на выборке."
    let question = "Кто проверит расчёт на выборке?"
    XCTAssertEqual(matches(question, docs: ["Проверить расчёт на выборке."],
                           meetings: [unassigned, other, recording]), [recording])
    XCTAssertEqual(matches("Кто проверит упаковку?", docs: [], meetings: [recording, other]), [other])
    XCTAssertEqual(matches("Кто отправит посылку?", docs: [], meetings: ["Я отправлю посылку."]), ["Я отправлю посылку."])
    XCTAssertEqual(matches("Кто проверит ответ?", docs: ["Павел должен проверить ответ."], meetings: []),
                   ["Павел должен проверить ответ."])
    XCTAssertTrue(matches("Найди «проверит расчёт»", docs: [], meetings: [recording]).isEmpty)
  }

  func testConversationalPrefaceAndActualTimeEvidence() {
    let timed = "В четверг Виктор отвезёт коробки в мастерскую."
    let unknown = "Виктор отвезёт коробки в мастерскую."
    for question in ["Скажи, когда Виктор отвезёт коробки?", "Когда же всё-таки Виктор отвезёт коробки?",
                     "Напомните, пожалуйста, когда Виктор отвезёт коробки?"] {
      XCTAssertEqual(matches(question, docs: [unknown, timed], meetings: []), [timed], question)
      XCTAssertEqual(matches(question, docs: [unknown], meetings: []), [], question)
    }
    XCTAssertEqual(matches("Скажи, кто отвезёт коробки?", docs: [unknown], meetings: []), [unknown])
    for other in ["в среде разработки", "в новой среде", "в сборке 2.10", "с ценой 1.12 рубля", "по версии 2.1",
                  "с оплатой за час", "для отчёта за год", "в следующей версии"] {
      let line = "Виктор отвезёт коробки \(other)."
      XCTAssertEqual(matches("Когда Виктор отвезёт коробки?", docs: [line], meetings: []), [], other)
    }
    let terms = ["в 14:30", "к 18.06", "до среды", "в конце мая", "завтра", "через три дня", "после проверки", "на следующей неделе",
                 "через час", "в конце месяца", "в 2028 году", "12.02.2028", "до 18 июня", "на этой неделе", "к 10 утра",
                 "до конца дня", "к вечеру", "к утру", "к обеду", "до обеда", "до конца рабочего дня", "на днях",
                 "в ближайшие дни", "на выходных", "в полдень", "к началу следующего месяца", "после обеда"]
    for time in terms {
      let line = "Виктор отвезёт коробки \(time)."
      XCTAssertEqual(matches("Когда Виктор отвезёт коробки?", docs: [line], meetings: []), [line])
    }
    let prompt = String(repeating: "Прошу учесть историю встреч и все решения. ", count: 12) + "Когда релиз?"
    XCTAssertTrue(WorkspaceEvidenceFocus(question: prompt).supports("Релиз состоится в ноябре.", terms: ["релиз"]))
    XCTAssertFalse(WorkspaceEvidenceFocus(question: "Когда Олег отправит файлы?")
      .supports("Надо уточнить срок, Олег отправит файлы.", terms: ["олег", "файл"]))
  }

  func testPriceKeepsItsModifierAndUnitWhenTheCaseChanges() {
    let old = "Старый тариф на доставку — 340 рублей за коробку."
    let current = "Новый тариф на доставку — 520 рублей за коробку."
    let weight = "Новый тариф на доставку — 12 рублей за килограмм."
    let near = "Новогодний тариф на доставку — 410 рублей за коробку."
    let rows = [old, weight, near, current]
    let question = "Сколько стоит доставка одной коробки по новому тарифу?"
    XCTAssertEqual(matches(question, docs: rows, meetings: []), [current])
    XCTAssertTrue(matches(question, docs: [old, weight, near], meetings: []).isEmpty)
    XCTAssertEqual(matches("Сколько стоит доставка одной коробки по старому тарифу?", docs: rows, meetings: []), [old])
    XCTAssertEqual(matches("Сколько стоит доставка килограмма по новому тарифу?", docs: rows, meetings: []), [weight])
    XCTAssertTrue(matches("Сколько стоит доставка палеты по новому тарифу?", docs: rows, meetings: []).isEmpty)
    XCTAssertTrue(matches("Найди «новому тарифу»", docs: rows, meetings: []).isEmpty)
    for word in ["зимой", "рядом", "новому"] {
      XCTAssertEqual(LocalQuestion("Найди «\(word)»").lookupText, word)
    }
  }

  func testDocumentAndMeetingCanDescribeDifferentVersionsOfTheSameEvent() {
    let paper = "Срок оплаты согласовали до 22 августа."
    let call = "Срок оплаты согласовали до 12 сентября."
    for question in ["Какой срок оплаты в документе?", "Покажи срок оплаты из файла"] {
      XCTAssertEqual(matches(question, docs: [paper], meetings: [call]), [paper])
    }
    for question in ["Какой срок оплаты утвердили на встрече?", "Срок оплаты из расшифровки"] {
      XCTAssertEqual(matches(question, docs: [paper], meetings: [call]), [call])
    }
    XCTAssertEqual(Set(matches("Сравни срок оплаты в документе и на встрече", docs: [paper], meetings: [call])),
                   Set([paper, call]))
  }

  func testShortCodeIsNotAPrepositionOrAnUnrelatedDueDate() {
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Коды", filename: "Коды.tsv")
    let items = [
      Evidence(link: Attachment(.meeting), title: "Встреча", text: "Мария подготовит документы к пятнице."),
      Evidence(link: Attachment(.doc), title: "Смета", text: "Нужна оплата 8700 рублей к пятнице."),
      Evidence(link: Attachment(file), title: file.title, text: "Тариф\tЦена\nК+\t8490\nК\t3100\nНочь\t7650")
    ]
    for (prompt, row) in [("Сколько стоит тариф К?", "К\t3100"), ("А К+?", "К+\t8490"),
                          ("А К?", "К\t3100"), ("Сколько стоит тариф К+?", "К+\t8490"),
                          ("Как называется тариф за 7650 рублей?", "Ночь\t7650")] {
      XCTAssertEqual(LocalAnswerEngine.rank(.init(prompt), items: items, limit: 4).map(\.body), [row], prompt)
    }
  }

  func testCompoundPaymentPurposeIsNotJustTheFirstWord() {
    let correct = "Оплата за доставку станков поступит 14 июля."
    let other = "Оплата за доставку мебели поступит 15 марта."
    let q = "Когда поступит оплата за доставку станков?"
    XCTAssertEqual(matches(q, docs: [other, correct], meetings: []), [correct])
    XCTAssertEqual(matches(q, docs: [other], meetings: []), [])
  }

  func testReverseLookupMatchesOnlyThePriceColumn() {
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "План", filename: "План.csv")
    let rows = ["Тариф;Количество;Стоимость в рублях", "Вариант 3800;42;8800",
                "Сирень;3800;4800", "Клевер;12;3800", "Мята;13;13800"]
    let q = LocalQuestion("Как называется тариф за 3800 рублей?")
    for include in [false, true] {
      let body = rows.filter { include || !$0.hasPrefix("Клевер") }.joined(separator: "\n")
      let item = Evidence(link: Attachment(file), title: file.title, text: body)
      XCTAssertEqual(LocalAnswerEngine.rank(q, items: [item], limit: 4).map(\.body), include ? [rows[3]] : [])
    }
  }

  func testReverseLookupRequiresConsistentCurrencyAcrossColumns() {
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Каталог", filename: "Каталог.csv")
    let question = LocalQuestion("Как называется тариф за 3800 рублей?")
    for label in ["currency", "Валюта"] {
      let rows = ["Тариф,Цена,\(label)", "Лотос,3800,USD", "Ирис,3800,евро", "Мак,3800,XYZ",
                  "Сирень,3800 USD,RUB", "Мята,3800 руб.,EUR", "Клевер,3800,RUB"]
      let item = Evidence(link: Attachment(file), title: file.title, text: rows.joined(separator: "\n"))
      XCTAssertEqual(LocalAnswerEngine.rank(question, items: [item], limit: 8).map(\.body), ["Клевер,3800,RUB"])
    }
    let euros = WorkspaceTable.Price(.init("Как называется тариф за 3800 евро?"))
    XCTAssertNotNil(euros)
    XCTAssertEqual(WorkspaceTable("Тариф;Цена (USD)")?.containsPrice(in: "Мак;3800 евро", matching: euros), false)
  }

  func testPlanIdentitySurvivesShortFollowUpsAndDistinguishesPunctuation() {
    let csv = ["Тариф;Цена", "Сирень Плюс;9390", "Сиреневый;2300", "Сирень;4275", "S+;7100", "S;3600",
               "AB 2;4200", "2 AB;2300", "C;3000", "C++;7730", "Север;5900", "Север+;6800", "Вариант 137;5137"]
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "План", filename: "План.csv")
    let item = Evidence(link: Attachment(file), title: file.title, text: csv.joined(separator: "\n"))
    for (query, index) in [
      ("А Сирень?", 3), ("Сколько будет стоить тариф Сирень?", 3), ("Сколько стоит тариф S?", 5),
      ("Сколько стоит тариф S+?", 4), ("А S+?", 4), ("А S?", 5), ("Назови цену тарифа 2 AB", 7),
      ("Сколько стоит тариф C++?", 9), ("Тариф Север+?", 11), ("Тариф Север?", 10),
      ("Сколько стоит тариф Вариант 137?", 12), ("Сколько стоит тариф C+?", nil), ("А ХХL?", nil)
    ] as [(String, Int?)] {
      XCTAssertEqual(LocalAnswerEngine.rank(.init(query), items: [item], limit: 4).map(\.body),
                     index.map { [csv[$0]] } ?? [], query)
    }
  }

  func testPaymentMustMatchItsNamedPurposeAcrossDocumentsAndLines() {
    let installation = "Оплата за монтаж поступит 12 января."
    let shipment = "Оплата за груз поступит 14 июня."
    let others = "Груз привезут 25 августа. Оплата за аренду — 14 мая."
    for source in [[installation, shipment, others], [installation + " " + shipment, others]] {
      XCTAssertEqual(matches("Когда поступит оплата за груз?", docs: source, meetings: []), [shipment])
      XCTAssertEqual(matches("Когда поступит оплата за монтаж?", docs: source, meetings: []), [installation])
      XCTAssertTrue(matches("Какой срок оплаты за ремонт?", docs: source, meetings: []).isEmpty)
    }
    let item = Evidence(link: Attachment(.doc), title: "Договор", text: "Оплата поступит 15 мая.")
    XCTAssertEqual(LocalAnswerEngine.rank(.init("Когда поступит оплата по договору?"), items: [item], limit: 2)
                   .map(\.body), ["Оплата поступит 15 мая."])
  }

  func testExactPlanNamesOutrankUpgradesRegardlessOfOrder() {
    let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Цены", filename: "Цены.csv")
    for body in [
      ["Сирень Плюс,9900", "Сирень,4275", "S,2500"],
      ["S,2500", "Сирень,4275", "Сирень Плюс,9900"]
    ] {
      let item = Evidence(link: Attachment(file), title: file.title, text: (["Тариф,Цена"] + body).joined(separator: "\n"))
      for (query, expected) in [
        ("Кратко, сколько стоит тариф Сирень?", ["Сирень,4275"]),
        ("Сколько стоит тариф Сирень?", ["Сирень,4275"]),
        ("Сколько стоит тариф Сирень Плюс?", ["Сирень Плюс,9900"]),
        ("Сколько стоит тариф XL?", []), ("Сколько стоит тариф M?", []),
        ("Сколько стоит тариф S?", ["S,2500"])
      ] {
        XCTAssertEqual(LocalAnswerEngine.rank(.init(query), items: [item], limit: 4).map(\.body), expected, query)
      }
    }
  }

  func testUnitsNeverComeFromPricesOrAnotherBatch() {
    let sentence = "Партия гравия — 250 кг."
    let source = "Партия Сапфир стоит 4700 рублей. Партия песка — 100 кг. " + sentence
    for question in ["Какой размер партии гравия?", "Какой объём партии гравия?"] {
      XCTAssertEqual(matches(question, docs: [source], meetings: []), [sentence])
    }
    XCTAssertTrue(matches("Какой размер партии Сапфир?", docs: [source], meetings: []).isEmpty)
  }

  func testPriceQuestionMustIdentifyTheItemWithinTheSameSentence() {
    let sentence = "Партия Сапфир стоит 4700 рублей."
    let source = sentence + " Партия Малахит стоит 8250 рублей."
    for q in ["Сколько рублей стоит тариф Слива?", "Сколько рублей стоит партия Рубин?", "Сколько стоит партия Сапфир-2?"] {
      XCTAssertTrue(matches(q, docs: [source], meetings: []).isEmpty, q)
    }
    XCTAssertEqual(matches("Сколько стоит партия Малахит?", docs: [source], meetings: []),
                   ["Партия Малахит стоит 8250 рублей."])
  }

  func testObjectsOfActionsAreNotSourceSelectors() {
    for q in ["Кто подготовит документы?", "Кто отправит файл?", "Кто назначит встречу?",
              "Когда пришлют запись?", "Кто согласует проектную документацию?", "Кто отдаст документы заказчику?"] {
      XCTAssertNil(LocalQuestion(q).material, q)
    }
    for q in ["В каком документе указан срок?", "Найди в документах срок", "Что указано в приложенном файле?",
              "Кто назначит встречу по документу?", "Перескажи документ", "Какой срок в последней версии документа?"] {
      XCTAssertEqual(LocalQuestion(q).material, .document, q)
    }
    for q in ["На какой встрече выбрали поставщика?", "Итоги встречи", "Что решили на созвоне?",
              "Кто подготовит документы на последней встрече?", "Кто пришлёт файл согласно записи?"] {
      XCTAssertEqual(LocalQuestion(q).material, .meeting, q)
    }
    XCTAssertNil(LocalQuestion("Сравни решение на встрече и в документе").material)
    XCTAssertTrue(LocalQuestion("Кто подготовит документы?").terms.contains("документ"))
    XCTAssertFalse(LocalQuestion("Кто упомянут в документе?").terms.contains("документ"))
  }

  func testReceiptIsNotAutomaticallyAFinancialTransaction() {
    let source = "Груз поступит 19 мая. Оплата за груз поступит 14 июня."
    let reversed = "Оплата за груз поступит 14 июня. Груз поступит 19 мая."
    XCTAssertEqual(matches("Когда поступит груз?", docs: [reversed], meetings: []), ["Груз поступит 19 мая."])
    XCTAssertEqual(matches("Когда поступит груз?", docs: [source], meetings: []), ["Груз поступит 19 мая."])
    XCTAssertEqual(matches("Когда поступит оплата?", docs: [source], meetings: []), ["Оплата за груз поступит 14 июня."])
  }

  func testConflictBetweenSourcesIsNeverResolvedByMixingNumbers() {
    let text = "Код УТ-9120 для склада. Код УТ-912 для офиса."
    for question in ["Код УТ-912", "Найди «УТ-912»"] {
      XCTAssertEqual(matches(question, docs: [text], meetings: []), ["Код УТ-912 для офиса."])
    }
    XCTAssertTrue(matches("Найди «УТ-91»", docs: [text], meetings: []).isEmpty)
    XCTAssertTrue(matches("Найди «УТ-912»", docs: ["Код УТ-9120 для склада. УТ и 912 тоже встречаются."], meetings: []).isEmpty)
  }

  func testAmountAndPaymentDeadlineAreIndependentFacts() {
    let text = "Договор истекает 1 мая. Платёж поступит до 23 апреля."
    XCTAssertEqual(matches("До какого числа перечислят деньги по договору?", docs: [text], meetings: []),
                   ["Платёж поступит до 23 апреля."])
    XCTAssertTrue(matches("Сколько денег поступит до 23 апреля?", docs: [text], meetings: []).isEmpty)
    let amount = "До 23 апреля должны заплатить 15 500 рублей."
    XCTAssertEqual(matches("Сколько денег поступит до 23 апреля?", docs: [amount], meetings: []), [amount])
    XCTAssertFalse(LocalQuestion("Сколько у нас проектов?").people)
  }

  func testUnassignedDirectiveIsNotAPersonAndCannotBorrowAnotherSentencesSubject() {
    let request = "Кому поручили проверить пропуска?"
    let unknown = "Проверить пропуска. Мария поедет на склад."
    XCTAssertTrue(matches(request, docs: [unknown], meetings: []).isEmpty)
    let fact = "Проверить пропуска поручили Ирине."
    XCTAssertEqual(matches(request, docs: [], meetings: [fact]), [fact])
  }

  func testQuestionsWithTwoKindsSurviveTheScopeFilter() {
    let question = "В инструкции был один маршрут, а на созвоне его поменяли. Какие там маршруты?"
    let first = "По инструкции маршрут идёт через порт."
    let second = "Новый маршрут идёт через парк."
    XCTAssertEqual(Set(matches(question, docs: [first], meetings: [second])), Set([first, second]))
  }

  func testFieldLabelAloneDoesNotMatchARequestForOneOfSeveralCodes() {
    let warehouse = "Код склада КЛ-100."
    let office = "Код офиса КЛ-101."
    XCTAssertEqual(matches("Напомни код склада", docs: [office, warehouse], meetings: []), [warehouse])
    XCTAssertTrue(matches("Напомни код ангара", docs: [office, warehouse], meetings: []).isEmpty)
  }

  func testOverviewDoesNotIncludeUnrelatedSentencesWhenAQuestionSpecifiesATopic() {
    let line = "Цвет формы — синий. Разгрузка у северного крыла."
    let q = "Что написано в документе про разгрузку?"
    XCTAssertEqual(matches(q, docs: [line], meetings: []), ["Разгрузка у северного крыла."])
    XCTAssertEqual(matches("Что в документе?", docs: [line], meetings: []), [line])
  }

  @MainActor func testLastMeetingCannotUsePrefixesOrConfuseSpeakerAndSubject() async throws {
    let model = Model.empty(name: "Испытания")
    let call = WorkspaceRecording(id: "materials", name: "Материалы", date: .now)
    model.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [
      .init(time: "00:12", speaker: "Антон", text: "Номер детали КЛ-4015.", key: "12#1"),
      .init(time: "00:32", speaker: "Антон", text: "Собрать маркировку.", key: "32#2")
    ] })
    for q in ["Был ли «КЛ-401» на последней встрече?", "Кому поручили собрать маркировку на последней встрече?"] {
      let result = try await model.meetingAnswer(q)
      let answer = try XCTUnwrap(result)
      XCTAssertNil(answer.source)
      XCTAssertTrue(answer.text.localizedCaseInsensitiveContains("не наш"))
    }
  }

  func testAnswerNeedsTheSubjectAndItsAttributeInOneSentence() {
    let paragraph = "Проверить пропуска. Антон проверит расчёт на выборке к пятнице."
    XCTAssertTrue(matches("Кому поручили проверить пропуска?", docs: [paragraph], meetings: []).isEmpty)
    let sheet = WorkspaceDocument(id: UUID(), version: UUID(), title: "Цены", filename: "Цены.csv")
    let table = Evidence(link: Attachment(sheet), title: sheet.title, text: "Тариф,Стоимость в рублях\nСирень,4275")
    let result = LocalAnswerEngine.rank(.init("Сколько рублей нам перечислят?"), items: [table], limit: 3)
    XCTAssertTrue(result.isEmpty)
  }

  func testCSVAnswerUsesVerifiedHeadersAndLiteralCells() throws {
    let header = try XCTUnwrap(WorkspaceTable("Тариф,Стоимость в рублях"))
    XCTAssertEqual(header.cells("\"Лето, \"\"июль\"\"\",3600"), ["Лето, \"июль\"", "3600"])
    XCTAssertNil(header.cells("Лето,избыток,3600"))
    XCTAssertNil(header.cells("\"Лето,3600"))
    XCTAssertNil(WorkspaceTable("Лето,3600"))
    XCTAssertEqual(Block.parse("> Тариф,Стоимость в рублях\n> [План](https://example.org),4275"),
                   [.quotedTable([["Тариф", "Стоимость в рублях"], ["[План](https://example.org)", "4275"]])])
    XCTAssertEqual(Block.parse("> Название;Цена\n> Сирень;42,75"),
                   [.quotedTable([["Название", "Цена"], ["Сирень", "42,75"]])])
    XCTAssertEqual(Block.parse("> Север, склад\n> Антон, проверить"), [.quote("Север, склад"), .quote("Антон, проверить")])
  }

  func testContractIsNotAnAgreementMadeAtAMeeting() {
    XCTAssertFalse(LocalQuestion("Когда договор на услуги вступит в силу?").decisions)
    XCTAssertFalse(LocalQuestion("По договору аренды какой срок?").asksProjectMemory)
    XCTAssertTrue(LocalQuestion("О чём договорились?").decisions)
    XCTAssertTrue(LocalQuestion("Какие договорённости по проекту?").asksProjectMemory)
  }

  func testDoNotLoseModifiersInDecisionAndAssignmentQuestions() {
    let decision = "Решили проверить фиолетовый образец на участке семь."
    let general = "Мария подготовит документы к пятнице."
    XCTAssertEqual(matches("Кто именно занимается документами?", docs: [], meetings: [general]), [general])
    let specific = "Вера подготовит таможенные документы к субботе."
    for question in ["Что решили с красным образцом?", "Что решили по образцу на участке восемь?",
                     "Кто занимается документами на оборудование?", "Кто подготовит товарные документы?"] {
      XCTAssertEqual(matches(question, docs: [], meetings: [decision, general, specific]), [], question)
    }
    for question in ["Что решили с фиолетовым образцом?", "Что решили по образцу на участке семь?"] {
      XCTAssertEqual(matches(question, docs: [], meetings: [decision, general, specific]), [decision], question)
    }
    for question in ["Кто занимается таможенными документами?", "Кто подготовит документы к субботе?"] {
      XCTAssertEqual(matches(question, docs: [], meetings: [decision, general, specific]), [specific], question)
    }
  }

  @MainActor func testFollowUpRetainsTheMeetingButFindsEvidencePerQuestion() async throws {
    let model = Model.empty(name: "Атлас")
    let call = WorkspaceRecording(id: "pilot", name: "Итоги пилота", date: .now)
    model.recordingSource = .init(list: { _ in [call] }, transcript: { _, _ in [
      .init(time: "01:08", speaker: "Я", text: "Решили проверить фиолетовый образец на участке семь.", key: "68.0#0"),
      .init(time: "01:44", speaker: "Участники", text: "Мария подготовит документы к пятнице.", key: "104.0#1")
    ] })
    model.threads[0].attachments = [Attachment(call)]
    for (text, expected) in [
      ("Кто подготовит документы и к какому сроку?", "104.0#1"),
      ("А что решили насчёт образца?", "68.0#0"),
      ("А что решили насчёт фиолетового образца?", "68.0#0"),
      ("А кто занимается документами?", "104.0#1"),
      ("А что решили по стоимости перевозки?", nil),
      ("Что решили насчёт красного образца?", nil),
      ("Кто подписал документы?", nil),
      ("Найди «образца»", nil)
    ] {
      model.threads[0].draft = text
      model.send()
      if let job = model.responding { await model.answerTasks[job]?.value }
      let exchange = try XCTUnwrap(model.threads[0].messages.last)
      XCTAssertEqual(exchange.question, text)
      XCTAssertEqual(exchange.citations.compactMap(\.segmentKey), expected.map { [$0] } ?? [], "\(text) — \(exchange.answer)")
      if expected == nil { XCTAssertTrue(exchange.citations.isEmpty, text) }
    }
  }

  @MainActor func testSpecificQuestionAboutNamedRecordingMustFindTheLineNotJustTheTitle() async throws {
    let model = Model.empty(name: "Группа")
    let call = WorkspaceRecording(id: "first", name: "План сезона", date: .distantPast)
    let unrelated = WorkspaceRecording(id: "next", name: "Проверка", date: .now)
    model.recordingSource = .init(list: { _ in [call, unrelated] }, transcript: { _, key in
      key == "first" ? [.init(time: "00:11", speaker: "А", text: "Начинаем.", key: "11#0"),
                        .init(time: "00:25", speaker: "Б", text: "Решили открыть две площадки.", key: "25#1")]
                     : [.init(time: "01:20", speaker: "А", text: "Решили перенести показ.", key: "80#0")]
    })
    model.threads[0].draft = "Что решили на встрече «План сезона»?"
    model.send()
    if let id = model.responding { await model.answerTasks[id]?.value }
    let message = try XCTUnwrap(model.threads[0].messages.last)
    XCTAssertTrue(message.answer.contains("две площадки"))
    XCTAssertFalse(message.answer.contains("показ"))
    XCTAssertEqual(message.citations.first?.segmentKey, "25#1")
  }
}
