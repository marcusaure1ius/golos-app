import Foundation

/// Some questions require a particular kind of evidence. A date is not a
/// monetary amount, and an infinitive in a checklist is not an assignment.
/// Both local quotations and provider previews apply this to one sentence.
public enum WorkspaceAnswerDetail: Sendable {
  case general, paymentDate, paymentAmount, amount, assignment

  public init(question: String) {
    let text = LocalQuestion.normalize(question)
    let words = Set(LocalQuestion.words(text))
    func has(_ markers: [String]) -> Bool { LocalQuestion.has(text, markers) }
    let funds = has(["деньг", "денег", "средств", "транш", "аванс", "на счет", "рубл", "евро", "доллар", "сумм"])
    let transfer = has(["оплат", "платеж", "заплат", "выплат", "перечисл"]) ||
      (funds && has(["перевед", "поступит", "поступят"]))
    if has(["какая сумма", "какую сумму", "какой сумм", "сумма платеж", "сумма оплат"]) ||
        (words.contains("сколько") && (has(["денег", "рубл", "евро", "доллар"]) ||
          (transfer && !has(["сколько дней", "сколько платеж", "сколько раз", "во сколько"])))) {
      self = transfer ? .paymentAmount : .amount
    } else if transfer && has(["когда", "срок", "дедлайн", "какого числа", "какому числу", "дату", "дата"]) {
      self = .paymentDate
    } else if !words.isDisjoint(with: ["кому", "кто", "кого", "кем"]) &&
                has(["поруч", "назначен", "назначили", "назначил ", "возлож", "ответствен", "отвечает", "занимается", "занимаются", "доверил"]) {
      self = .assignment
    } else {
      self = .general
    }
  }

  private static let money = try! NSRegularExpression(
    pattern: #"(?:\d(?:[\d\s.,]*\d)?\s*(?:тыс\.?|млн|млрд)?\s*(?:₽|\$|€|руб(?:л\p{L}*|\.)?|р\.|доллар\p{L}*|евро|usd|eur|rub)(?!\p{L})|[₽$€]\s*\d)"#)
  private static let payment = ["оплат", "платеж", "заплат", "выплат", "перечисл", "перевод", "перевед", "деньг", "денег"]

  var synonyms: [String] {
    switch self {
    case .paymentDate: ["оплат", "платеж", "перечисл", "выплат"]
    case .paymentAmount: ["оплат", "заплат", "перечисл", "поступит", "выплат"]
    case .amount: ["рубл", "сумм"]
    default: []
    }
  }

  var absence: String {
    switch self {
    case .amount, .paymentAmount: "не нашёл подтверждённой суммы"
    case .paymentDate: "не нашёл срока оплаты"
    case .assignment: "не нашёл, кому поручили эту работу"
    case .general: "не нашёл совпадений"
    }
  }

  public func supported(by sentence: String, terms: [String], table: WorkspaceTable? = nil) -> Bool {
    guard self != .general else { return true }
    guard !sentence.isEmpty else { return false }
    let text = LocalQuestion.normalize(sentence)
    switch self {
    case .general: return true
    case .paymentDate:
      return LocalQuestion.has(text, Self.payment) &&
        (LocalQuestion.has(text, LocalAnswerEngine.deadlineTerms) ||
          text.range(of: #"\d{1,2}[./-]\d{1,2}"#, options: .regularExpression) != nil)
    case .amount, .paymentAmount:
      if self == .paymentAmount && !LocalQuestion.has(text, Self.payment + ["поступит", "поступят"]) { return false }
      return Self.money.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil ||
        table?.containsPrice(in: sentence) == true
    case .assignment:
      let terms = terms.filter { term in
        !term.hasSuffix("ть") && !term.hasSuffix("тся") &&
          !["поруч", "отвеча", "занима", "назнач", "ответствен", "возлож", "довер", "сдела"].contains(where: term.hasPrefix)
      }
      let words = Set(LocalQuestion.words(text))
      if !terms.isEmpty && !terms.contains(where: { LocalAnswerEngine.matches($0, in: words) }) { return false }
      if LocalQuestion.has(text, ["не назначен", "не определен", "не указан", "не поручен", "никому"]) { return false }
      if LocalQuestion.has(text, ["ответственн", "исполнител", "назначили", "поручили", "поручено", "отвечает", "занимается", "занимаются"]) { return true }
      // A named subject or a role can express responsibility directly.
      let parts = sentence.split(whereSeparator: \.isWhitespace)
      guard let first = parts.first, parts.count > 1,
            !first.lowercased().hasSuffix("ть"), !first.lowercased().hasSuffix("ться") else { return false }
      return LocalQuestion.has(text, ["проверит", "сделает", "подготовит", "должен", "должна", "возьмет",
                                      "пришлет", "будет", "откроет", "отправит", "соберет"])
    }
  }
}
