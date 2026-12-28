import Foundation
import Testing
@testable import WorkspaceKit
@testable import golos_meet

/// Exercises a real chat turn, including project membership, extraction, SQLite,
/// on-device retrieval, quotation and the link the user can open. No network,
/// user library, system clock, private recordings or generated answers.
@MainActor @Suite(.serialized) struct WorkspaceAnswerQualityTests {
    private struct Probe {
        let question: String, owner: Int, expected: [String], excluded: [String]
        let first: String?, file: String?, group: Bool, allReferences: [String], direct: String?
        init(_ question: String, _ first: String?, _ expected: [String] = [], excluding excluded: [String] = [],
             owner: Int = 0, file: String? = nil, group: Bool = false, allReferences: [String] = [], direct: String? = nil) {
            self.question = question
            self.first = first
            self.expected = expected
            self.excluded = excluded
            self.owner = owner
            self.file = file
            self.group = group
            self.allReferences = allReferences
            self.direct = file ?? direct
        }
    }

    @MainActor private final class SourceReads {
        var identifiers = Set<String>()
        func record(_ source: String) { identifiers.insert(source) }
    }

    private struct Result: Encodable {
        let number: Int, question: String, answer: String, references: [String], failures: [String]
        let durationMS: Int
        let comparisons: [Int]
        let selectedSource: String?
    }

    private static let cases: [Probe] = [
        .init("Какой размер партии песка?", "A/Фасовка.txt", ["250 кг"], excluding: ["190", "4700", "8250"]),
        .init("На встрече «Итоги пилота» кто подготовит документы?", "pilot/104", ["Мария"], excluding: ["Антон", "Аркадий"], direct: "pilot"),
        .init("Кратко, сколько стоит тариф Сирень?", "A/Цены.csv", ["4275"], excluding: ["9990", "3800", "Сиреневый", "2900"]),
        .init("А Сирень?", "A/Цены.csv", ["4275"], excluding: ["9990", "7910", "2900", "8600"]),
        .init("Сколько будет стоить тариф Сирень?", "A/Цены.csv", ["4275"], excluding: ["9990", "7910"]),
        .init("Сколько стоит тариф Вариант 137?", "A/Каталог.csv", ["5137"], excluding: ["5136", "5138", "9000"]),
        .init("Сколько стоит тариф S+?", "A/Цены.csv", ["8600"], excluding: ["2900", "9990"]),
        .init("А S?", "A/Цены.csv", ["2900"], excluding: ["8600", "9990"]),
        .init("Когда поступит оплата за доставку станков?", nil, excluding: ["14 июля", "10 января", "19 июня"]),
        .init("Сколько стоит тариф К?", "A/Коды.tsv", ["3100"], excluding: ["8490", "Мария", "пятнице", "груз", "К+"], allReferences: ["A/Коды.tsv"]),
        .init("А К+?", "A/Коды.tsv", ["8490"], excluding: ["3100", "Мария", "пятнице"], allReferences: ["A/Коды.tsv"]),
        .init("А К?", "A/Коды.tsv", ["3100"], excluding: ["8490", "Мария", "пятнице"], allReferences: ["A/Коды.tsv"]),
        .init("Сколько рублей стоит тариф Цикламен?", "A/Каталог.csv", ["7200", "Цена"], excluding: ["9000", "5800", "Вариант"]),
        .init("Сколько стоит тариф Цикламен?", "A/Каталог.csv", ["7200", "Цена"], excluding: ["9000", "5800"], file: "Каталог.csv"),
        .init("Сколько стоит тариф Сирень Плюс?", "A/Цены.csv", ["9990"], excluding: ["4275", "3800"]),
        .init("Сколько стоит тариф XL?", nil, excluding: ["4275", "2900", "4700"]),
        .init("Сколько стоит тариф M?", nil, excluding: ["4275", "2900", "4700"]),
        .init("Сколько стоит тариф S?", "A/Цены.csv", ["2900"], excluding: ["4275", "9990", "3800"]),
        .init("Назови цену тарифа Сирень", "A/Цены.csv", ["4275"], excluding: ["9990", "7910"]),
        .init("Сколько стоит партия Сапфир?", "A/Условия.txt", ["4700"], excluding: ["8250", "4275"]),
        .init("Сколько рублей стоит партия Малахит?", "A/Условия.txt", ["8250"], excluding: ["4700"]),
        .init("Сколько стоит партия Рубин?", nil, excluding: ["4700", "8250", "4275"]),
        .init("Сколько рублей стоит тариф Ромашка?", nil, excluding: ["4275", "3800", "4700", "8250"]),
        .init("Сколько рублей стоит тариф Слива?", nil, excluding: ["Сирень", "4275", "3800"]),
        .init("Сколько рублей стоит тариф Клевер?", "A/Цены.csv", ["3800"], excluding: ["4275", "4700", "8250"]),
        .init("Когда поступит груз?", "A/Доставка.txt", ["19 июня"], excluding: ["10 января", "14 июля"]),
        .init("Когда поступит оплата?", "A/Договор.txt", ["10 января"], excluding: ["19 июня", "14 июля"], file: "Договор.txt"),
        .init("Когда поступит оплата?", "A/Договор.txt", ["10 января", "14 июля", "Доставка", "Договор"],
              excluding: ["19 июня"], allReferences: ["A/Договор.txt", "A/Доставка.txt"]),
        .init("Когда поступит оплата по договору?", "A/Договор.txt", ["10 января"], excluding: ["14 июля", "19 июня"]),
        .init("Когда поступит оплата за груз?", "A/Доставка.txt", ["14 июля"], excluding: ["10 января", "19 июня"]),
        .init("Когда поступит оплата за монтаж?", nil, excluding: ["10 января", "14 июля", "19 июня"]),
        .init("Кто подготовит документы к пятнице?", "pilot/104", ["Мария"], excluding: ["Антон", "Аркадий"]),
        .init("Кто подготовит документы?", "pilot/104", ["Мария"], excluding: ["Аркадий"]),
        .init("Когда Мария подготовит документы?", "pilot/104", ["к пятнице"], excluding: ["Аркадий"]),
        .init("Кто подготовит документы к пятнице на встрече «Итоги пилота»?", "pilot/104", ["Мария"], excluding: ["Аркадий"], direct: "pilot"),
        .init("Кто отправит файлы?", "pilot/118", ["Олег"], excluding: ["Мария"]),
        .init("Кто назначит встречу?", "A/Поручения.txt", ["Алёна"], excluding: ["Мария", "Олег"]),
        .init("Когда назначат встречу по инструкции?", nil, excluding: ["Мария", "Олег", "Алёна"]),
        .init("Кто включит запись по документу?", "A/Поручения.txt", ["Павел"], excluding: ["Алёна"]),
        .init("Сколько стоит тариф Сирень?", "A/Цены.csv", ["4275", "Стоимость в рублях"], excluding: ["3800", "6850"]),
        .init("Сколько стоит Клевер?", "A/Цены.csv", ["3800"], excluding: ["4275", "4700", "8250"]),
        .init("Сколько стоит тариф Слива?", nil, excluding: ["4275", "3800"]),
        // This exact phrase occurs in both sources. Require both results in either order.
        .init("Найди «пропуск на разгрузку»", "A/Инструкция.txt", ["47Б", "76А"], allReferences: ["A/Инструкция.txt", "pilot/12"]),
        .init("Какой пропуск на разгрузку указан в документе?", "A/Инструкция.txt", ["47Б"], excluding: ["76А"]),
        .init("Что сказали про пропуск на разгрузку на встрече?", "pilot/12", ["76А"], excluding: ["47Б"]),
        .init("Что решили на последней встрече?", "pilot/36", ["восточном"], excluding: ["западном"], direct: "pilot"),
        .init("Что решили на последней встрече про причал?", "pilot/36", ["восточном"], excluding: ["западном"], direct: "pilot"),
        .init("Кто проверит расчёт на выборке?", "pilot/67", ["Антон", "расчёт", "выборке"]),
        .init("Кто проверит расчет на выборке на последней встрече?", "pilot/67", ["Антон"], direct: "pilot"),
        .init("Что решили на встрече про парковку?", "parking/24", ["этаж"]),
        .init("Что решили на последней встрече про парковку?", nil, excluding: ["этаж"], direct: "pilot"),
        .init("Сколько стоит тариф Сирень?", "B/Цены.csv", ["6850"], excluding: ["4275", "3800"], owner: 1),
        .init("Что решили на последней встрече?", "south/10", ["западном"], excluding: ["восточном"], owner: 1, direct: "south"),
        .init("Что решили на последней встрече?", "south/10", ["западном", "Юг"], excluding: ["восточном"], group: true, direct: "south"),
        .init("Где находится код РМ-581?", "A/Инструкция.txt", ["стойке"], excluding: ["РМ-5810"]),
        .init("Найди «РМ-5810»", "A/Справочник.txt", ["сейфе"], excluding: ["стойке"]),
        .init("Найди «РМ-58»", nil, excluding: ["5810", "581"]),
        .init("Сколько стоит тариф Сирень?", nil, excluding: ["4275", "3800"], file: "Инструкция.txt"),
        .init("Когда заканчивается договор аренды?", "A/Договор.txt", ["18 марта"]),
        .init("Когда заканчивается договор аренды?", "A/Договор.txt", ["18 марта"], file: "Договор.txt"),
        .init("Что сказано в файле «Инструкция.txt» про разгрузку?", "A/Инструкция.txt", ["47Б"], excluding: ["76А", "РМ-581"], direct: "Инструкция.txt"),
        .init("Когда отгрузка макетов?", "A/Справочник.txt", ["19 мая"], excluding: ["18 марта"]),
        .init("Какой размер партии гравия?", nil, excluding: ["4275", "3800"]),
        .init("Кто проверит расчёт на выборке?", nil, excluding: ["Антон"], owner: 1),
        .init("Сколько стоит Клевер?", "A/Цены.csv", ["3800"], excluding: ["4275"], file: "Цены.csv"),
        .init("Что решили на встрече «Итоги пилота»?", "pilot/36", ["восточном"], direct: "pilot"),
        .init("Какая цена у тарифа Сирень в таблице?", "A/Цены.csv", ["4275"], excluding: ["3800"]),
        .init("Найди «кварцевый фонарь»", "B/Инструкция.txt", ["1029"], group: true),
        .init("Найди «кварцевый фонарь»", nil, excluding: ["1029"])
    ]

    /// Independently authored after the first baseline. In particular, a true
    /// nearby statement is not an answer to an absent amount or assignee.
    private static let followUp: [Probe] = [
        .init("До какого числа нам должны перечислить деньги по договору?", "A/Договор.txt", ["Оплата поступит до 10 января"], excluding: ["18 марта", "14 июля"]),
        .init("Что на последнем созвоне обещал сделать Антон и к какому сроку?", "pilot/67", ["Антон проверит расчёт на выборке к пятнице"], excluding: ["выполнено"], direct: "pilot"),
        .init("Напомни, какой код лежит на стойке?", "A/Инструкция.txt", ["РМ-581 находится на стойке"], excluding: ["РМ-5810", "сейф"]),
        .init("Какой из наших кодов убрали в сейф?", "A/Справочник.txt", ["РМ-5810 хранится в сейфе"], excluding: ["на стойке"]),
        .init("У нас в инструкции один пропуск, а на созвоне вроде поменяли. Какие там номера?", "A/Инструкция.txt",
              ["номер 47Б", "заменили на 76А"], allReferences: ["A/Инструкция.txt", "pilot/12"]),
        .init("Как называется тариф за 3800 рублей?", "A/Цены.csv", ["Клевер,3800"], excluding: ["Сирень", "9991"]),
        .init("У меня есть 9991 рубль. Какой тариф стоит ровно столько?", "B/Цены.csv", ["Клевер,9991"], excluding: ["3800", "6850"], owner: 1),
        .init("К какому времени надо открыть ворота?", "B/Инструкция.txt", ["Открыть ворота к полудню"], excluding: ["1029"], owner: 1),
        .init("Что у нас числится под номером 1029?", "B/Инструкция.txt", ["Кварцевый фонарь имеет номер 1029"], excluding: ["Пропуск", "стойке"], owner: 1),
        .init("В чём разница между решениями по причалу у Севера и Юга?", "pilot/36",
              ["восточном причале", "западном причале", "Север", "Юг"], group: true, allReferences: ["pilot/36", "south/10"]),
        .init("А сколько денег нам перечислят до 10 января?", nil, excluding: ["4275", "3800"]),
        .init("Кому поручили открыть ворота к полудню?", nil, excluding: ["Антон"], owner: 1),
        .init("Что в файле «Инструкция.txt» про код РМ-581?", "A/Инструкция.txt",
              ["РМ-581 находится на стойке"], excluding: ["47Б", "РМ-5810"], direct: "Инструкция.txt"),
        .init("Кто на последней встрече взял на себя упаковку образцов?", nil, excluding: ["Антон"], direct: "pilot"),
        .init("Найди «Пропуск на разгр» на последней встрече.", nil, excluding: ["76А"], direct: "pilot"),
        .init("Что решили на последней встрече про причал?", "south/10", ["Юг", "западном"], group: true, direct: "south"),
        .init("Сколько рублей нам перечислят?", nil, excluding: ["Сирень", "Клевер", "4275", "3800"]),
        .init("Что сказано в файле «Инструкция.txt» про разгрузку?", "A/Инструкция.txt",
              ["47Б"], excluding: ["РМ-581"], file: "Инструкция.txt"),
        .init("Что решили насчёт образца?", "pilot/68", ["фиолетовый образец"], excluding: ["восточном", "западном", "пятнице"]),
        .init("Что решили на встрече насчёт фиолетового образца?", "pilot/68", ["участке семь"], excluding: ["восточном", "пятнице"]),
        .init("Что решили насчёт красного образца?", nil, excluding: ["фиолетовый", "участке семь"]),
        .init("Кто занимается документами?", "pilot/104", ["Мария"], excluding: ["Олег", "Антон"]),
        .init("Кто подписал документы?", nil, excluding: ["Мария", "Олег"]),
        .init("Найди в расшифровке точное слово «образца»", nil, excluding: ["фиолетовый", "участке семь"]),
        .init("Что решили насчёт стоимости перевозки?", nil, excluding: ["участке", "подготовит"]),
        .init("Что решили по поводу образца?", nil, excluding: ["участке", "фиолетовый"], owner: 1),
        .init("Что решили с красным образцом?", nil, excluding: ["фиолетовый"]),
        .init("Что решили с фиолетовым образцом?", "pilot/68", ["участке семь"]),
        .init("Что решили по образцу на участке восемь?", nil, excluding: ["семь"]),
        .init("Что решили по образцу на участке семь?", "pilot/68", ["фиолетовый"]),
        .init("Кто занимается таможенными документами?", nil, excluding: ["Мария"]),
        .init("Кто подготовит товарные документы?", nil, excluding: ["Мария"]),
        .init("Кто занимается документами на оборудование?", nil, excluding: ["Мария"]),
        .init("Кто подготовит документы к субботе?", nil, excluding: ["Мария"]),
        .init("На встрече кто подготовит документы к пятнице?", "pilot/104", ["Мария"]),
        .init("Кто именно занимается документами?", "pilot/104", ["Мария"], excluding: ["Олег"]),
        .init("Кто конкретно занимается таможенными документами?", nil, excluding: ["Мария", "Олег"])
    ]

    // Kept separate from the initial corpus. These started as questions
    // entered through the native UI after importing a previously unseen file.
    private static let delivery = [
        Probe("Сколько стоит доставка одной коробки по новому тарифу?", "A/Перевозка.txt", ["520 рублей"], excluding: ["340"]),
        Probe("Сколько стоит доставка одной коробки по новому тарифу?", "A/Перевозка.txt", ["520 рублей"],
              excluding: ["340"], file: "Перевозка.txt"),
        Probe("Какой новый тариф на доставку?", "A/Перевозка.txt", ["520 рублей"], excluding: ["340"]),
        Probe("Сколько стоила доставка по старому тарифу?", "A/Перевозка.txt", ["340 рублей"], excluding: ["520"]),
        Probe("Какой адрес доставки согласовали?", "A/Перевозка.txt", ["Полевая улица, дом 14"], excluding: ["Солнечную"]),
        Probe("Кто должен проверить упаковку и когда?", "A/Перевозка.txt", ["До среды Полина"], excluding: ["Антон", "образец"],
              allReferences: ["A/Перевозка.txt"]),
        Probe("Когда Виктор отвезёт коробки?", "A/Перевозка.txt", ["В четверг Виктор"], excluding: ["среды"]),
        Probe("Кто проверит пломбу?", nil, excluding: ["Полина", "Антон", "образец"]),
        Probe("Кто проверит упаковку к пятнице?", nil, excluding: ["среды", "Антон"]),
        Probe("Когда Антон проверит упаковку?", nil, excluding: ["среды", "пятнице"]),
        Probe("Сколько стоит доставка палеты по новому тарифу?", nil, excluding: ["340", "520"]),
        Probe("Кто отправит накладную?", "pilot/128", ["Я отправлю накладную во вторник"], excluding: ["Олег", "Решили"]),
        Probe("Кто проверит стропы?", nil, excluding: ["Решили", "Полина"]),
        Probe("Скажи, кто проверит упаковку?", "A/Перевозка.txt", ["Полина"], excluding: ["Антон"]),
        Probe("Напомните, когда Виктор отвезёт коробки?", "A/Перевозка.txt", ["в четверг"]),
        Probe("Уточните, пожалуйста, кто проверит расчёт на выборке?", "pilot/67", ["Антон"]),
        Probe("Когда Олег отправит файлы?", nil, excluding: ["Олег отправит файлы"]),
        Probe("Когда решили проверить фиолетовый образец?", nil, excluding: ["семь"]),
        Probe("Когда Виктор отвезёт коробки?", nil, excluding: ["Виктор"], file: "Инструкция.txt"),
        Probe("Кто проверит упаковку?", nil, excluding: ["Полина"], owner: 1)
    ]

    @Test func literalSearchWithoutInstalledModels() async throws { try await run(weights: nil) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_MEET_E5_FOLDER"] != nil))
    func hybridSearchWithLocalE5() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["GOLOS_MEET_E5_FOLDER"])
        let url = URL(fileURLWithPath: folder)
        try await EmbeddingModelInstaller(root: url).verifyFolder(url)
        if let folder = ProcessInfo.processInfo.environment["GOLOS_ANSWER_REPORT"] {
            try await measureParaphrases(url, report: URL(fileURLWithPath: folder))
        }
        try await run(weights: url)
    }

    /// Distinct positive paraphrases and unrelated probes. Record scores
    /// for the local model only, never attach user documents or questions.
    private func measureParaphrases(_ url: URL, report: URL) async throws {
        let engine = try await E5TextEmbedding(folder: url)
        let passages = [
            "Проверить расчёт на выборке поручили Антону.",
            "Посетители оставляют машины на втором этаже паркинга.",
            "Возврат денег покупателям занимает пять рабочих дней.",
            "Решили остановиться на западном причале.",
            "Встречу с поставщиками отменили из-за забастовки.",
            "При потере пропуска позвоните дежурному по номеру 584.",
            "Регистрация на семинар откроется через неделю.",
            "Тариф,Стоимость в рублях\nСирень,4275\nКлевер,3800",
            "Договор аренды заканчивается 18 марта. Оплата поступит до 10 января.",
            "Код РМ-5810 хранится в сейфе. Отгрузка макетов согласована на 19 мая."
        ]
        let related = ["Кто будет сверять вычисления на тестовых данных?", "Где можно припарковать автомобиль?",
                       "Сколько ждать возмещения оплаты?", "Куда пришвартуем судно?",
                       "Почему не будет переговоров с подрядчиками?", "Что делать, если потерял карточку доступа?",
                       "Когда появится запись на мастер-класс?", "Цена Сирени?",
                       "Когда истекает срок найма помещения?", "Где лежит шифр?"]
        let unrelated = ["Сколько стоит тариф Слива?", "Какой размер партии гравия?", "Что с горячей водой?",
                         "Когда дедлайн проекта?", "Почему отключили электричество?", "Покажи материалы по рекламе",
                         "Где наше оборудование?", "Какие цвета у логотипа?", "Кому поручили подготовку релиза?", "Код авторизации"]
        let documents = try await engine.embed(passages, purpose: .passage)
        var rows = [[String: Any]]()
        for (n, question) in (related + unrelated).enumerated() {
            let words = LocalQuestion(question).lookupText ?? question
            var row: [String: Any] = ["question": question, "target": n < related.count ? n : -1]
            for (key, text) in [("full", question), ("prefix", words)] {
                let vector = try #require(try await engine.embed([text], purpose: .query).first)
                let scores = try documents.map { try vector.cosineSimilarity(to: $0) }
                row[key] = scores
            }
            rows.append(row)
        }
        let bytes = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try bytes.write(to: report.appendingPathComponent("paraphrases.json"), options: .atomic)
    }

    private func run(weights: URL?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("answer-quality-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProjectStore(url: root.appendingPathComponent("knowledge.sqlite"))
        let meetings = root.appendingPathComponent("meetings"), documents = root.appendingPathComponent("documents")
        let importer = DocumentImporter(store: store, root: documents)
        let a = try await store.createProject(name: "Север").id
        let b = try await store.createProject(name: "Юг").id
        for (owner, path, value) in [
            (a, "Перевозка.txt", """
                Отгрузка для мастерской

                Неделю назад заказчики обсуждали доставку на улицу Солнечную. Этот вариант отклонили.
                Согласовали другой адрес доставки — Полевая улица, дом 14.
                Старый тариф составлял 340 рублей.
                Новый тариф на доставку — 520 рублей за коробку.

                Сроки и исполнители

                До среды Полина проверит упаковку.
                В четверг Виктор отвезёт коробки в мастерскую.
                """),
            (a, "Цены.csv", "Тариф,Стоимость в рублях\nСирень Плюс,9990\nСирень,4275\nКлевер,3800\nS+,8600\nS,2900\nСиреневый,7910"),
            (a, "Инструкция.txt", "Пропуск на разгрузку имеет номер 47Б.\nКод РМ-581 находится на стойке."),
            (a, "Поручения.txt", "Алёна назначит встречу на 1 марта. Павел включит запись. Аркадий подготовит смету к пятнице."),
            (a, "Коды.tsv", "Тариф\tЦена\nК+\t8490\nК\t3100\nНочь\t7650"),
            (a, "Каталог.csv", (["Тариф;Цена"] + (1...145).map { "Вариант \($0);\(5000 + $0)" }
                + ["Цикламен Плюс;9000", "Цикламен;7200", "Лаванда;5800"]).joined(separator: "\r\n")),
            (a, "Доставка.txt", "Оплата за груз поступит 14 июля. Груз поступит 19 июня."),
            (a, "Условия.txt", "Партия Сапфир стоит 4700 рублей. Партия Малахит стоит 8250 рублей."),
            (a, "Фасовка.txt", "Партия песка — 250 кг. Партия цемента — 190 кг."),
            (a, "Договор.txt", "Договор аренды заканчивается 18 марта. Оплата поступит до 10 января."),
            (a, "Справочник.txt", "Код РМ-5810 хранится в сейфе. Отгрузка макетов согласована на 19 мая."),
            (b, "Цены.csv", "Тариф,Стоимость в рублях\nСирень,6850\nКлевер,9991"),
            (b, "Инструкция.txt", "Кварцевый фонарь имеет номер 1029. Открыть ворота к полудню.")
        ] {
            let url = root.appendingPathComponent(path)
            try Data(value.utf8).write(to: url, options: .atomic)
            _ = try await importer.importFile(id: UUID(), url: url, projectIDs: [owner]) { _ in }
        }
        let calls: [(UUID, String, String, [(Int, String)])] = [
            (a, "parking", "Первая встреча", [
                (24, "Решили отдать под парковку второй этаж.")]),
            (a, "pilot", "Итоги пилота", [
                (12, "Пропуск на разгрузку заменили на 76А."),
                (36, "Решили остановиться на восточном причале."),
                (67, "Антон проверит расчёт на выборке к пятнице."),
                (68, "Решили проверить фиолетовый образец на участке семь."),
                (104, "Мария подготовит документы к пятнице."),
                (118, "Олег отправит файлы."),
                (122, "Решили проверить стропы."),
                (128, "Я отправлю накладную во вторник.")]),
            (b, "south", "Итоги пилота", [
                (10, "Решили остановиться на западном причале.")])
        ]
        var recordings = [UUID: [WorkspaceRecording]](), transcript = [String: [WorkspaceLine]]()
        for (index, call) in calls.enumerated() {
            let (owner, id, title, rows) = call
            let directory = meetings.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let segments: [[String: Any]] = rows.map { ["start": $0.0, "end": $0.0 + 3, "text": $0.1] }
            let data = try JSONSerialization.data(withJSONObject: ["meetingId": id, "segments": segments])
            try data.write(to: directory.appendingPathComponent("transcript.json"))
            try await store.assignMeeting(id, to: [owner])
            recordings[owner, default: []].append(.init(id: id, name: title, date: Date(timeIntervalSince1970: Double(index))))
            transcript[id] = rows.enumerated().map { index, pair in
                .init(time: String(format: "%02d:%02d", pair.0 / 60, pair.0 % 60), speaker: "Участник",
                      text: pair.1, key: "\(pair.0).0#\(index)")
            }
        }
        let runtime = LocalIndexingService(store: store, meetingsRoot: meetings, inspect: {
            guard let weights else { return nil }
            return .init(model: .e5Small, folder: weights, load: { try await E5TextEmbedding(folder: weights) })
        })
        await runtime.start()
        await runtime.waitUntilIdle()
        let search = KnowledgeSearchService(store: store, meetingsRoot: meetings, documentsRoot: documents,
            prepare: { try await runtime.synchronizeForSearch() }, queryEmbedding: { try await runtime.embedQuery($0) },
            sourceChanged: { await runtime.changed(source: $0) })
        let adapter = WorkspaceKnowledgeAdapter(store: store, search: search, meetingsRoot: meetings, documentsRoot: documents)
        let meter = ChatSearchMeter()
        let reads = SourceReads()
        let knowledge = WorkspaceKnowledge(
            read: { owner, document in
                let result = try await adapter.read(owner, document: document)
                await reads.record(document.filename)
                return result
            }, lookup: { try await meter.record(adapter.lookup($0, query: $1.words, question: $1.question, kind: $1.material?.sourceKind)) },
            extract: { try await WorkspaceKnowledgeAdapter.extract($0) }, groupLookup: { try await meter.record(adapter.lookup($0, query: $1.words, question: $1.question, kind: $1.material?.sourceKind)) },
            memory: WorkspaceMemory(prepare: { try await adapter.prepareNote($0, source: $1) },
                                    read: { try await adapter.overview($0) }), enqueue: { _, _ in })
        let library = WorkspaceKit.Library(location: root.appendingPathComponent("Answers.json"), knowledge: knowledge)
        library.url = nil
        library.projects = [.empty(name: "Север", id: a), .empty(name: "Юг", id: b)]
        let docs = try await store.documents()
        for model in library.projects {
            model.linked = true
            library.wire(model)
            model.availableDocuments = docs.filter { $0.projectIDs.contains(model.uid) }.map(\.chatDocument)
            model.recordingSource = .init(list: { recordings[$0, default: []] }, transcript: { owner, id in
                guard recordings[owner]?.contains(where: { $0.id == id }) == true else { return [] }
                reads.record(id)
                return transcript[id] ?? []
            }, revision: { owner, id in
                guard recordings[owner]?.contains(where: { $0.id == id }) == true else { return nil }
                return (try? KnowledgeSearchSourceReader.transcriptIdentity(id, in: meetings)).map(WorkspaceMemory.lineDigest)
            })
        }

        let mode = weights == nil ? "literal" : "hybrid"
        let sample = try await adapter.lookup(a, query: "отгрузка")
        #expect(sample.entries.contains(where: \.semantic) == (weights != nil))
        var results = [Result]()
        for (n, test) in (Self.cases + Self.followUp + Self.delivery).enumerated() {
            reads.identifiers.removeAll()
            let model = library.projects[test.owner]
            model.threads[0].messages = []
            model.scope = test.group ? "Все проекты" : "Весь проект"
            if let file = test.file {
                let ref = try #require(model.availableDocuments.first { $0.filename == file })
                model.threads[0].attachments = [WorkspaceKit.Attachment(ref)]
            }
            model.threads[0].draft = test.question
            let start = ContinuousClock.now
            model.send(using: .local)
            if let job = model.responding { await model.answerTasks[job]?.value }
            let duration = start.duration(to: .now).components
            let answer = try #require(model.threads[0].messages.last)
            var errors = [String]()
            if answer.status != nil || answer.answer.isEmpty { errors.append("Не получен ответ") }
            let refs = answer.citations.map { ref -> String in
                if !test.group, let owner = ref.ownerID, owner != model.uid { errors.append("Другой проект") }
                if let doc = ref.document, let row = docs.first(where: { $0.id == doc.id }) {
                    if doc.version != row.currentVersion.id || ref.segmentKey == nil { errors.append("Нет версии или места") }
                    if !test.group && !row.projectIDs.contains(model.uid) { errors.append("Нет доступа к файлу") }
                    return (row.projectIDs.contains(a) ? "A/" : "B/") + doc.filename
                }
                if let id = ref.recordingID, let key = ref.segmentKey,
                   let line = transcript[id]?.first(where: { $0.key == key }) {
                    if !test.group && recordings[model.uid]?.contains(where: { $0.id == id }) != true { errors.append("Нет доступа к встрече") }
                    if ref.recordingDigest != WorkspaceMemory.lineDigest(line.text) { errors.append("Непроверенная реплика") }
                    return id + "/" + String(key.prefix(while: { $0.isNumber }))
                }
                return "?"
            }
            let expected = test.allReferences.isEmpty ? [test.first].compactMap { $0 } : test.allReferences
            if refs.sorted() != expected.sorted() { errors.append("Неверный набор ссылок") }
            for phrase in test.expected where !answer.answer.localizedCaseInsensitiveContains(phrase) { errors.append("Нет «\(phrase)»") }
            for phrase in test.excluded where answer.answer.localizedCaseInsensitiveContains(phrase) { errors.append("Лишнее «\(phrase)»") }
            if test.first == nil && !answer.answer.localizedCaseInsensitiveContains("не наш") {
                errors.append("Нужен явный ответ об отсутствии подтверждения")
            }
            let scans = await meter.take()
            if let selected = test.direct {
                if !scans.isEmpty || reads.identifiers != [selected] { errors.append("Не прочитан выбранный источник или открыт посторонний") }
            } else if !ChatSearchMeter.validates(scans, hybrid: weights != nil) {
                errors.append("Фактический режим поиска отличается от ожидаемого")
            }
            results.append(.init(number: n + 1, question: test.question, answer: answer.answer, references: refs, failures: errors,
                                 durationMS: Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000), comparisons: scans, selectedSource: test.direct == nil ? nil : reads.identifiers.first))
        }
        await runtime.stop()
        let failed = results.filter { !$0.failures.isEmpty }
        if let path = ProcessInfo.processInfo.environment["GOLOS_ANSWER_REPORT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(results).write(to: URL(fileURLWithPath: path).appendingPathComponent(mode + ".json"), options: .atomic)
        }
        print("ANSWER_QUALITY \(mode) \(results.count - failed.count)/\(results.count)")
        for row in failed {
            Issue.record("\(mode) [\(row.number)] \(row.question) → \(row.references) \(row.failures)")
        }
    }
}
