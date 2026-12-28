import Foundation

/// Evaluate the requested subject on one quote, independently of how a
/// candidate chunk was found. Local display and the consent preview must
/// never use neighbouring sentences or another row to prove a match.
public struct WorkspaceEvidenceFocus: Sendable {
  private let detail: WorkspaceAnswerDetail
  private let subjects: Set<String>
  private let constraints: Set<String>
  private let products: Set<String>
  private let rowName: WorkspaceTable.Name?
  private let quantity: Bool
  private let price: Bool
  private let requestedPrice: WorkspaceTable.Price?
  private let arrival: Bool
  private let asksWho: Bool
  private let needsTime: Bool
  private var paymentContext: Set<String> = []
  private var acceptsSourceLabel = false

  public var requiresEvidence: Bool {
    needsTime || price || requestedPrice != nil || quantity || detail != .general || rowName != nil || !subjects.isEmpty || !products.isEmpty || !constraints.isEmpty
  }

  public init(question: String) {
    self = LocalQuestion(question).evidenceFocus
  }

  init(_ query: LocalQuestion, subjectRoots: Set<String>) {
    detail = query.detail
    asksWho = query.people && query.literal == nil
    needsTime = query.when && query.literal == nil && !query.pricing
    price = query.pricing && detail == .general
    requestedPrice = WorkspaceTable.Price(query)
    if query.literal == nil && (detail == .paymentAmount || detail == .paymentDate) {
      // «за монтаж» describes the payment itself. «по договору» can also
      // identify a document by title or its opening subject.
      let words = LocalQuestion.words(query.normalized)
      for (i, word) in words.enumerated() where (word == "за" || word == "по") && i + 1 < words.count {
        let next = LocalQuestion.root(words[i + 1])
        if word == "по" && !["договор", "счет", "заказ", "контракт", "смет", "накладн"].contains(next) { continue }
        if !query.terms.contains(next) || ["скольк", "какой", "дней", "какое", "что"].contains(next) { continue }
        acceptsSourceLabel = word == "по"
        // Match the entire named purpose, e.g. «за доставку станков».
        // A common verb, a date or «доставка» alone cannot resolve that.
        for token in words.dropFirst(i + 1) {
          if ["из", "на", "до", "в", "по", "за", "к", "когда", "уже"].contains(token) { break }
          if ["поступ", "перечисл", "оплат", "заплат", "ожида", "будет"].contains(where: token.hasPrefix) { break }
          let key = LocalQuestion.root(token)
          if query.terms.contains(key) { paymentContext.insert(key) }
        }
        break
      }
    }
    var subjects = query.literal == nil ? subjectRoots : []
    // A partial noun phrase can select the opposite decision. Require
    // both «красного» and «образца» in the same sentence, not two hits.
    var constraints = Self.topicOfDecision(query)
    // «поступит» can refer to money, a shipment, an application, etc.
    // The verb and the presence of a date alone are not an answer.
    arrival = query.literal == nil && query.when && detail == .general &&
      query.terms.contains(where: { $0.hasPrefix("поступ") })
    if arrival {
      subjects.formUnion(query.terms.filter { !$0.hasPrefix("поступ") && $0.count > 3 })
    }
    // Numbers in prose are subject to the same constraint as numbers in
    // a table. A currency or column label does not identify a product.
    quantity = query.literal == nil && LocalQuestion.has(query.withoutLiteral,
      ["размер партии", "объем партии", "сколько штук", "сколько единиц", "количество товара"])
    if (query.pricing || quantity) && detail != .paymentAmount {
      products = Self.tableKeys(query.terms).subtracting(Self.priceLabels)
    } else { products = [] }
    rowName = WorkspaceTable.Name(request: query, priced: query.pricing || quantity)
    self.subjects = subjects
    // Background sentences may locate a source, but need not be repeated
    // word for word in the answer to the final question.
    var terms = query.terms
    if (query.people || query.when), let clause = query.withoutLiteral.components(separatedBy: ". ").last,
       clause != query.withoutLiteral, LocalQuestion.words(clause).contains(where: { ["кто", "кому", "когда"].contains($0) }) {
      let words = Set(LocalQuestion.words(clause).map(LocalQuestion.root))
      terms = terms.filter(words.contains)
    }
    let specificAction = query.literal == nil && (query.people || query.when) &&
      (detail == .general || detail == .assignment) && terms.count >= (query.when ? 1 : 2)
    if specificAction || (!subjectRoots.isEmpty && (query.people || query.when)) {
      // For «кто подготовит товарные документы к субботе» the object,
      // action, qualifier and deadline must all describe the same event.
      // Generic assignment wording need not be repeated verbatim.
      for term in terms where !subjects.contains(term) {
        if query.when && ["времен", "время", "дня", "дату", "дата", "дат", "дедлайн"].contains(term) { continue }
        if detail == .assignment && ["поруч", "ответствен", "отвеча", "назначен", "назначил",
                                    "возлож", "довер", "занима"].contains(where: term.hasPrefix) { continue }
        constraints.insert(term)
      }
    }
    self.constraints = constraints
  }

  private static func topicOfDecision(_ query: LocalQuestion) -> Set<String> {
    guard query.decisions, query.literal == nil else { return [] }
    let tokens = LocalQuestion.words(query.normalized)
    guard let start = tokens.firstIndex(where: { ["насчет", "про", "поводу", "касательно", "по", "о", "об", "с", "со"].contains($0) })
    else { return [] }
    var topic = Set<String>()
    for word in tokens.dropFirst(start + 1) {
      if ["у", "между", "или", "кто", "когда", "что"].contains(word) { break }
      let stem = LocalQuestion.root(word)
      if query.terms.contains(stem) { topic.insert(stem) }
    }
    return topic
  }

  public func inSource(title: String, body: String) -> Self {
    guard acceptsSourceLabel && !paymentContext.isEmpty else { return self }
    var copy = self
    let heading = LocalQuestion.normalize(title)
    let opening = LocalQuestion.normalize(String(body.prefix(100).prefix { !".!?\n".contains($0) }))
    // Never borrow the subject of a neighbouring payment.
    let label = LocalQuestion.has(opening, ["оплат", "платеж", "перечисл", "выплат"]) ? heading : heading + " " + opening
    let words = Set(LocalQuestion.words(label))
    if paymentContext.allSatisfy({ LocalAnswerEngine.matches($0, in: words) }) {
      copy.paymentContext = []
    }
    return copy
  }

  private static let priceLabels: Set<String> = [
    "парт", "размер", "модел", "марка", "марк", "серия", "единиц", "штук", "ценник", "стоить", "обойдется",
    "обойдутся", "рубль", "денег", "деньг", "бюджет", "объем", "итого", "сейчас", "ровн", "стольк",
    "вариант", "стоил", "склад", "упаковк", "пакет", "услуг", "актуальн", "всего", "общая"
  ]

  private static let tableLabels: Set<String> = [
    "тариф", "назван", "строк", "таблиц", "товар", "продукт", "стоимост", "цену",
    "цена", "прайс", "рубл", "рублей", "количеств", "значен", "сумм", "позиц", "евро", "доллар"
  ]

  public static func tableKeys<S: Sequence>(_ terms: S) -> Set<String> where S.Element == String {
    Set(terms).subtracting(tableLabels)
  }

  // Price, date and quantity are often different numbers in a single line.
  // A bare price cannot establish the size of an order.
  private static let units = try! NSRegularExpression(
    pattern: #"(?i)\d(?:[\s\d.,]*\d)?\s*(?:шт(?:ук\p{L}*)?|кг|тонн\p{L}*|единиц\p{L}*|ед|упаков\p{L}*|комплект\p{L}*|экземпляр\p{L}*|м[²³]|метр\p{L}*|литр\p{L}*)(?!\p{L})"#)

  /// A question about timing needs a temporal expression in the quote.
  /// The word "срок" or a coincidental substring ("надо") is insufficient.
  private static let timePattern = try! NSRegularExpression(pattern: [
    #"\b(?:сегодня|вчера|позавчера|завтра|послезавтра|утром|днем|вечером|ночью|полудню|полуночи|сразу|немедленно)\b"#,
    #"\b(?:к|до|с|перед|после|в|на)\s+(?:утр[ау]|вечер[ау]?|обед[ау]?|полден[ья]|полудня|полноч[ьи]|выходн(?:ые|ых)|днях)\b"#,
    #"\b(?:(?:до|к|в|с)\s+(?:начал[ауе]|кон(?:ца|цу|це)|середин[ые])|в течение)\s+(?:этого\s+|следующего\s+|рабочего\s+){0,2}(?:дня|смены|суток)\b"#,
    #"\bв\s+(?:ближайшие|следующие)\s+(?:дни|выходные|сутки)\b"#,
    #"\b(?:(?:понедельник|вторник|четверг)(?:а|у|ам)?|сред[ау]|(?:до|со|накануне)\s+среды|(?:к|ко)\s+среде(?!\s+(?:разработки|обитания|выполнения|тестирования|сборки))|пятниц[ауые]|суббот[ауые]|воскресень[еяю])\b"#,
    #"\b(?:январ[ьяе]|феврал[ьяе]|март[ае]?|апрел[ьяе]|ма[йяе]|ию[нл][ьяе]|август[ае]?|(?:сент|окт|но|дек)ябр[ьяе])\b"#,
    #"\b(?:[01]?\d|2[0-3]):[0-5]\d\b|\b\d{4}-\d{2}-\d{2}\b|\b(?:0?[1-9]|[12]\d|3[01])[./-](?:0?[1-9]|1[0-2])[./-]\d{2,4}\b"#,
    #"\b(?:до|к|с|на|по|срок|дата|дедлайн)\s*(?:[—:-]\s*)?(?:0?[1-9]|[12]\d|3[01])[./-](?:0?[1-9]|1[0-2])\b"#,
    #"\b(?:в|до|к|с|на|около)\s+(?:[01]?\d|2[0-3])\s+(?:утра|дня|вечера|ночи|час\p{L}*)\b"#,
    #"\b(?:через|спустя|в течение|за последние|до конца|в начале|в конце|к началу|к концу|в середине|в|на|к|каждую|каждый|следующ\p{L}*)\s+(?:[\p{L}\d]+\s+){0,2}(?:недел[юиеяь]|месяц(?:а|е|ев)?|квартал[ае]?|год[ау]?|час(?:а|ов)?|минут[аыу]?)\b"#,
    #"\b(?:через|в течение|спустя|за)\s+(?:[\p{L}\d]+\s+){0,3}(?:день|дня|дней|сутки|суток)\b"#,
    #"\b(?:после|перед|по завершении|по готовности|при получении)\s+\p{L}+"#,
    #"\b(?:дата|срок|дедлайн)\s+(?:пока\s+)?не\s+(?:извест\p{L}*|определ\p{L}*|назнач\p{L}*|установ\p{L}*|согласован\p{L}*|указан\p{L}*)\b"#
  ].joined(separator: "|"))

  public func supports(_ sentence: String, terms: [String], header: WorkspaceTable? = nil,
                       rowKeys: Set<String> = []) -> Bool {
    guard detail.supported(by: sentence, terms: terms, table: header) else { return false }
    if needsTime {
      let lower = LocalQuestion.normalize(sentence)
      guard Self.timePattern.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil else { return false }
    }
    if let header, let requestedPrice, !header.containsPrice(in: sentence, matching: requestedPrice) { return false }
    if price && !WorkspaceAnswerDetail.amount.supported(by: sentence, terms: terms, table: header) {
      let lower = LocalQuestion.normalize(sentence)
      guard lower.contains("бесплатн") ||
        (lower.contains(where: \.isNumber) && LocalQuestion.has(lower, LocalAnswerEngine.priceTerms)) else { return false }
    }
    if header == nil && rowName?.supportsShortCode(in: sentence) == false { return false }
    if quantity && header?.containsQuantity(in: sentence) != true &&
        Self.units.firstMatch(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) == nil {
      return false
    }
    if arrival && LocalQuestion.has(LocalQuestion.normalize(sentence),
                                    ["оплат", "платеж", "аванс", "деньг", "денег", "рубл", "выплат"]) { return false }
    if let rowName, let header {
      guard let name = header.productName(in: sentence) else {
        // A table of IDs, dates or quantities need not have a name column.
        return header.cells(sentence) != nil && supportsTerms(in: sentence, rowKeys: rowKeys)
      }
      guard rowName.matches(name) else { return false }
    }
    return supportsTerms(in: sentence, rowKeys: rowKeys)
  }

  /// "Кто проверит расчёт?" can be answered by a named speaker saying
  /// "Я проверю расчёт". A bare instruction "Проверить расчёт" cannot
  /// identify anyone. Compare full forms within this quote only.
  private func supportsAction(_ term: String, in words: Set<String>) -> Bool {
    guard asksWho, term.count >= 6, term.hasSuffix("ит"), term.allSatisfy(\.isLetter) else {
      return LocalAnswerEngine.matches(term, in: words)
    }
    if words.contains(term) { return true }
    let stem = term.dropLast(2)
    if let consonant = stem.last {
      let ending = "бвмпф".contains(consonant) ? "лю" : ("жчшщ".contains(consonant) ? "у" : "ю")
      if words.contains(String(stem) + ending) { return true }
    }
    guard words.contains(term + "ь") else { return LocalAnswerEngine.matches(term, in: words) }
    return !words.isDisjoint(with: ["должен", "должна", "должны", "обещал", "обещала", "поручили",
                                    "попросили", "вызвался", "вызвалась", "обязался", "обязалась"])
  }

  private func supportsTerms(in sentence: String, rowKeys: Set<String>) -> Bool {
    guard !subjects.isEmpty || !rowKeys.isEmpty || !products.isEmpty || !paymentContext.isEmpty || !constraints.isEmpty else { return true }
    let words = Set(LocalQuestion.words(LocalQuestion.normalize(sentence)))
    func matches(_ term: String) -> Bool { LocalAnswerEngine.matches(term, in: words) }
    return constraints.allSatisfy { supportsAction($0, in: words) } &&
      paymentContext.allSatisfy(matches) && products.allSatisfy(matches) &&
      (subjects.isEmpty || subjects.contains(where: matches)) &&
      (rowKeys.isEmpty || rowKeys.contains(where: matches))
  }
}
