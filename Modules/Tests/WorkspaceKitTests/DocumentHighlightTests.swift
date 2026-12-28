import XCTest
@testable import WorkspaceKit

final class DocumentHighlightTests: XCTestCase {
  private let file = WorkspaceDocument(id: UUID(), version: UUID(), title: "Стоимость", filename: "Стоимость.csv")
  private let csv = "Тариф,Стоимость,Дата\nСирень,4275 рублей,15 марта\nКлевер,3800 рублей,20 апреля"
  private let clover = "Клевер,3800 рублей,20 апреля"

  func testPaletteKeepsBoundedPlainTextAndNavigatesUsingTheOriginalRange() throws {
    let text = String(repeating: "Пример ", count: 130) + "Ёлка **Север**\n№\t7321 " + String(repeating: "Далее ", count: 330)
    let passage = WorkspacePassage(id: "p", location: "Страница 3", text: text)
    let indexed = WorkspaceMatch(source: .document(file), passage: passage, semantic: false)
    let hit = PaletteHit(indexed, link: Attachment(file, passage: passage), query: "елка")
    let shown = try XCTUnwrap(hit.excerpt)
    XCTAssertEqual(shown.match, "Ёлка")
    XCTAssertTrue(shown.leading.hasPrefix("…"))
    XCTAssertTrue(shown.trailing.contains("**Север** № 7321"))
    XCTAssertLessThan(shown.styled.characters.count, 150)
    let range = try XCTUnwrap(hit.link.documentHighlight?.range(in: text))
    XCTAssertEqual(String(text[range]), "Ёлка")
    XCTAssertFalse(String(decoding: try JSONEncoder().encode(hit.link), as: UTF8.self).contains("Север"))
    let fuzzy = PaletteHit(indexed, link: Attachment(file, passage: passage), query: "розовый платок")
    XCTAssertEqual(fuzzy.excerpt?.match, "")
    XCTAssertLessThan(try XCTUnwrap(fuzzy.excerpt?.styled.characters.count), 132)
    XCTAssertNil(fuzzy.link.documentHighlight)
    let repeatHit = PaletteHit(indexed, link: Attachment(file, passage: passage), query: "далее")
    XCTAssertNil(repeatHit.link.documentHighlight)
  }

  func testLocalAnswerAndApprovedExcerptHighlightTheSameDataRowWithoutDuplicatingText() throws {
    let passage = WorkspacePassage(id: "paper0", location: "Фрагмент 1", text: csv)
    let doc = Evidence(link: Attachment(file, passage: passage), title: file.title, text: csv)
    let results = LocalAnswerEngine.rank(.init("Сколько рублей стоит тариф Клевер?"), items: [doc], limit: 2)
    let local = LocalAnswerEngine.answer(results, files: [])
    let source = try XCTUnwrap(local.sources.first)
    let index = try XCTUnwrap(source.documentHighlight)
    let bytes = try JSONEncoder().encode(source)
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Клевер"))
    XCTAssertEqual(try JSONDecoder().decode(Attachment.self, from: bytes).documentHighlight, index)
    let match = WorkspaceMatch(source: .document(file), passage: passage, semantic: true,
                               excerpt: "Тариф,Стоимость,Дата\n" + clover)
    XCTAssertEqual(match.highlight, index)
    let grid = try XCTUnwrap(WorkspaceTable.Display(csv, filename: file.filename, highlight: index))
    XCTAssertEqual(grid.selected, 2)
    XCTAssertEqual(grid.rows.count, 3)
    XCTAssertEqual(grid.rows[2], ["Клевер", "3800 рублей", "20 апреля"])
    XCTAssertNil(index.range(in: csv.replacingOccurrences(of: "3800", with: "0800")))
  }

  func testProseUnicodeAndAmbiguousOrObsoleteRanges() throws {
    let quote = "Цена — 20 ₽."
    let body = "👩🏻‍💻 Условия. " + quote + " Версия 3."
    let found = try XCTUnwrap(DocumentHighlight(in: body, excerpt: quote, filename: "Договор.txt"))
    let range = try XCTUnwrap(found.range(in: body))
    XCTAssertEqual(String(body[range]), quote)
    XCTAssertNil(found.range(in: "Старый текст"))
    XCTAssertNil(DocumentHighlight(in: body + quote, excerpt: quote, filename: "Договор.txt"))
    XCTAssertNil(DocumentHighlight(in: body, excerpt: "…другой фрагмент", filename: "Договор.txt"))
    let bad = Data(#"{"start":9223372036854775807,"length":-1,"digest":"?"}"#.utf8)
    XCTAssertNil(try JSONDecoder().decode(DocumentHighlight.self, from: bad).range(in: body))
  }

  func testLegacyPriceRowFollowsVerifiedQuoteAcrossTheOldOverlap() throws {
    let previous = "Тариф;Цена\nВариант 128;5128\nВариант 129;5129"
    let old = "т 128;5128\nВариант 129;5129\nЦикламен Плюс;9000\nЦикламен;7200"
    let next = "Тариф;Цена\nЦикламен Плюс;9000\nЦикламен;7200"
    let pages = [
      WorkspacePassage(id: "2", location: "Строки 129–130", text: previous,
                       original: .init(text: previous + "\nЦикла", location: "Фрагмент 2")),
      WorkspacePassage(id: "3", location: "Строки 131–132", text: next,
                       original: .init(text: old, location: "Фрагмент 3"))
    ]
    for (source, quote, expected, row) in [
      (old, "Вариант 129;5129", 0, 2),
      (old, "Цикламен Плюс;9000", 1, 1),
      (next, "Цикламен;7200", 1, 2)
    ] {
      let pin = try XCTUnwrap(DocumentHighlight(in: source, excerpt: quote, filename: file.filename))
      let selected = DocumentSelection.resolve(pages, id: "3", highlight: pin, filename: file.filename)
      XCTAssertEqual(selected.passages, pages)
      XCTAssertEqual(selected.id, pages[expected].id)
      let text = pages[expected].text
      let range = try XCTUnwrap(selected.highlight?.range(in: text))
      XCTAssertEqual(String(text[range]), quote)
      XCTAssertEqual(WorkspaceTable.Display(text, filename: file.filename, highlight: selected.highlight)?.selected, row)
    }
    let split = "Вариант 129;5129\nЦикламен Плюс;9000"
    let pin = try XCTUnwrap(DocumentHighlight(in: old, excerpt: split, filename: file.filename))
    let original = DocumentSelection.resolve(pages, id: "3", highlight: pin, filename: file.filename)
    XCTAssertEqual(original.passages.map(\.location), ["Фрагмент 2", "Фрагмент 3"])
    XCTAssertEqual(original.passages[1].text, old)
    XCTAssertEqual(original.highlight, pin)
    let stale = DocumentSelection.resolve(pages, id: "other", highlight: pin, filename: file.filename)
    XCTAssertEqual(stale.id, "other")
    XCTAssertEqual(stale.passages, pages)
  }

  func testDoNotInterpretProseMixedRowsOrPartialLinesAsColumns() throws {
    XCTAssertNil(WorkspaceTable.Display(csv, filename: "Письмо.md", highlight: nil))
    XCTAssertNil(WorkspaceTable.Display(csv + "\nнеполная строка", filename: "Отчёт.csv", highlight: nil))
    XCTAssertNil(WorkspaceTable.Display("Тариф,Цена\n\"Много\nстрок\",42", filename: "Отчёт.csv", highlight: nil))
    let tsv = "Название\tЦена\r\n[Текст](https://example.org)\t100 рублей\r\n"
    let rendered = try XCTUnwrap(WorkspaceTable.Display(tsv, filename: "Файл.TSV", highlight: nil))
    XCTAssertEqual(rendered.rows[1][0], "[Текст](https://example.org)")
    XCTAssertNil(rendered.selected)
  }

  func testMultipleAdjacentRowsNeverLoseTheHighlight() throws {
    let table = "Тариф,Цена\nСирень Плюс,9990\nСирень,4275\nКлевер,3800"
    let mark = try XCTUnwrap(DocumentHighlight(in: table, excerpt: "Тариф,Цена\nСирень Плюс,9990\nСирень,4275", filename: file.filename))
    let grid = try XCTUnwrap(WorkspaceTable.Display(table, filename: file.filename, highlight: mark))
    XCTAssertEqual(grid.selected, 1)
    XCTAssertEqual(grid.selectedRows, [1, 2])
  }

  func testAnchorFollowsRowInsteadOfVariableCellWidthsAndRejectsStaleText() throws {
    let rows = (1...90).map { "Цена \($0),\($0 == 1 ? String(repeating: "1", count: 250) : "1200")" }
    let body = (["Тариф,Цена"] + rows).joined(separator: "\n")
    for (i, ratio) in [(0, 0.0), (44, 0.5), (89, 1.0)] {
      let mark = try XCTUnwrap(DocumentHighlight(in: body, excerpt: rows[i], filename: file.filename))
      XCTAssertEqual(mark.verticalAnchor(in: body, filename: file.filename), ratio, accuracy: 0.04)
      XCTAssertEqual(mark.verticalAnchor(in: "другая версия", filename: file.filename), 0)
    }
  }
}
