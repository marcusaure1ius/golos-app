import Foundation

/// A small, conservative reader for already-extracted rows. Reject ambiguous
/// separators and multiline fields instead of guessing which number is a price.
public struct WorkspaceTable: Sendable {
  public let header: [String]
  public let line: String
  private let separator: Character

  private static let labels: Set<String> = [
    "имя", "название", "тариф", "товар", "продукт", "услуга", "срок", "сумма", "цена", "стоимость",
    "артикул", "количество", "идентификатор", "позиция", "номер", "статус", "дата", "платёж", "платеж",
    "id", "name", "price", "cost", "date", "value", "amount", "currency", "валюта"
  ]
  private static let prices: Set<String> = ["стоимость", "цена", "сумма", "платеж", "amount", "price", "cost"]

  public init?(_ line: String) {
    guard line.utf8.count <= 1024, !line.contains(where: \.isNewline) else { return nil }
    let separators = ["\t", ";", ","].compactMap { symbol -> (Character, [String])? in
      let marker = Character(symbol)
      guard line.contains(marker), let row = Self.fields(line, marker), (2...10).contains(row.count),
            row.allSatisfy({ label in
              let key = LocalQuestion.normalize(label)
              let base = key.prefix(while: \.isLetter)
              return Self.labels.contains(key) || (Self.prices.contains(String(base))
                && [" в рублях", ", руб.", " (руб.)", " (₽)", ", ₽", " ₽", " в евро", " (usd)", " (rub)", " (eur)", " (руб)", " в долларах"].contains(String(key.dropFirst(base.count))))
            }) else { return nil }
      return (marker, row)
    }
    guard separators.count == 1, let found = separators.first else { return nil }
    (separator, header) = found
    self.line = line
  }

  public func cells(_ row: String) -> [String]? {
    guard row.utf8.count <= 4096, !row.contains(where: \.isNewline),
          let fields = Self.fields(row, separator), fields.count == header.count else { return nil }
    return fields
  }

  /// In a named column compare the ordered label, including modifiers like
  /// "+". The search index alone cannot distinguish S, S+ or S++.
  struct Name: Sendable {
    private let key: [String]
    private static let columns: Set<String> = ["тариф", "товар", "продукт", "услуг", "позици"]
    private static let punctuation: Set<Character> = ["+", "#", "-", "_", "/"]

    init?(request: LocalQuestion, priced: Bool) {
      let words = Set(LocalQuestion.words(request.withoutLiteral))
      let hasField = !words.isDisjoint(with: ["тариф", "тарифа", "тарифу", "тарифе", "продукт", "товар", "услуга", "позиция"])
      let followUp = request.normalized.hasPrefix("а ") || request.normalized.hasPrefix("и ")
      // Explicit phrase search may deliberately match multiple different rates.
      guard (request.literal == nil || priced) && (priced || hasField || followUp) else { return nil }
      // A reverse lookup by amount has a price as its key, not a product
      // called e.g. "3800". A numbered name like "Вариант 137" stays intact.
      if request.normalized.range(of: #"\d\s*(?:руб|евро|доллар|₽|[$€]|usd|eur|rub)"#, options: .regularExpression) != nil {
        return nil
      }
      let tokens = Self.tokens(request.literal ?? request.normalized)
      let meaningful = Set(request.terms)
      let selected = tokens.filter { token in
        guard let first = token.first, first.isLetter || first.isNumber else { return true }
        return meaningful.contains(token) && !Self.columns.contains(token) &&
          !["стоить", "цену", "цена", "цене", "рубл", "рублей", "количеств", "назван", "размер",
            "объем", "товар", "парт", "скольк", "стоит", "стоят", "стоимост", "таблиц", "единиц", "штук"].contains(token)
      }
      guard selected.contains(where: { $0.contains(where: \.isLetter) || (hasField && $0.contains(where: \.isNumber)) })
      else { return nil }
      key = selected
    }

    func supportsShortCode(in sentence: String) -> Bool {
      guard let first = key.first, first.count <= 2,
            key.dropFirst().allSatisfy({ $0.first.map(Self.punctuation.contains) ?? false }) else { return true }
      let tokens = Self.tokens(LocalQuestion.normalize(sentence))
      for i in tokens.indices where i > 0 && tokens[i] == first && Self.columns.contains(tokens[i - 1]) {
        let suffix = tokens[i...]
        if suffix.starts(with: key), suffix.dropFirst(key.count).first.flatMap(\.first).map(Self.punctuation.contains) != true {
          return true
        }
      }
      return false
    }

    func matches(_ name: String) -> Bool {
      let candidate = Self.tokens(LocalQuestion.normalize(name))
      if candidate == key { return true }
      if let first = candidate.first, Self.columns.contains(first) {
        return candidate.dropFirst().elementsEqual(key)
      }
      return false
    }

    private static func tokens(_ value: String) -> [String] {
      var tokens: [String] = [], word = ""
      func flush() {
        if !word.isEmpty {
          tokens.append(LocalQuestion.root(word))
          word.removeAll(keepingCapacity: true)
        }
      }
      for char in value {
        if char.isLetter || char.isNumber { word.append(char) }
        else {
          flush()
          if punctuation.contains(char) { tokens.append(String(char)) }
        }
      }
      flush()
      return tokens
    }
  }

  func productName(in row: String) -> String? {
    guard let columns = cells(row),
          let index = header.firstIndex(where: {
            ["тариф", "название", "товар", "услуга", "продукт", "позиция", "name"].contains(LocalQuestion.normalize($0))
          }) else { return nil }
    return columns[index]
  }

  func containsQuantity(in row: String) -> Bool {
    guard let columns = cells(row) else { return false }
    return zip(header, columns).contains { label, value in
      let key = LocalQuestion.normalize(label).prefix(while: \.isLetter)
      return ["количество", "quantity", "шт", "объем"].contains(String(key)) && value.contains(where: \.isNumber)
    }
  }

  /// The amount in a reverse lookup belongs in a price column. A plan
  /// number, quantity or date in the same row is not evidence of a price.
  struct Price: Sendable {
    private let digits: String
    private let currency: String
    private static let pattern = try! NSRegularExpression(
      pattern: #"(?<![\p{L}\p{N}.,])(\d+(?:[.,]\d+)?)\s*(рубл\p{L}*|руб|₽|евро|€|доллар\p{L}*|[$]|usd|eur|rub)(?!\p{L})"#)

    init?(_ request: LocalQuestion) {
      let query = request.withoutLiteral
      let matches = Self.pattern.matches(in: query, range: NSRange(query.startIndex..., in: query))
      guard matches.count == 1, let match = matches.first,
            let number = Range(match.range(at: 1), in: query),
            let unit = Range(match.range(at: 2), in: query),
            let denomination = Self.denomination(String(query[unit])) else { return nil }
      digits = Self.amount(String(query[number]))
      currency = denomination
    }

    private static func denomination(_ text: String) -> String? {
      switch text.trimmingCharacters(in: CharacterSet(charactersIn: " .()")) {
      case "рубль", "рубля", "рублей", "рублях", "руб", "₽", "rub": return "rub"
      case "евро", "€", "eur": return "eur"
      case "доллар", "доллара", "долларов", "долларах", "$", "usd": return "usd"
      default: return nil
      }
    }

    func matchesCurrency(_ text: String) -> Bool {
      Self.denomination(LocalQuestion.normalize(text)) == currency
    }

    private static func amount(_ text: String) -> String {
      var value = text.replacingOccurrences(of: ",", with: ".")
      if value.contains(".") {
        while value.last == "0" { value.removeLast() }
        if value.last == "." { value.removeLast() }
      }
      return value
    }

    func matches(value: String, label: String) -> Bool {
      let normalized = LocalQuestion.normalize(value)
      let suffix = label.drop(while: \.isLetter).drop(while: { " ,(".contains($0) })
      let headerUnit = suffix.hasPrefix("в ") ? suffix.dropFirst(2) : suffix
      if !headerUnit.isEmpty && !matchesCurrency(String(headerUnit)) { return false }

      guard let start = normalized.firstIndex(where: \.isNumber) else { return false }
      let amount = normalized[start...].prefix(while: { $0.isNumber || $0 == "," || $0 == "." })
      let before = normalized[..<start], after = normalized[start...].dropFirst(amount.count)
      return (before.isEmpty || matchesCurrency(String(before))) &&
        (after.isEmpty || matchesCurrency(String(after))) && Self.amount(String(amount)) == digits
    }
  }

  func containsPrice(in row: String, matching price: Price? = nil) -> Bool {
    guard let columns = cells(row) else { return false }
    // A denomination in its own column is just as binding as a unit in
    // the amount or in its heading. Never treat an unknown code as RUB.
    if let price {
      for (key, value) in zip(header, columns) where ["валюта", "currency"].contains(LocalQuestion.normalize(key)) {
        guard price.matchesCurrency(value) else { return false }
      }
    }
    return zip(header, columns).contains { label, value in
      let key = LocalQuestion.normalize(label).prefix(while: \.isLetter)
      return Self.prices.contains(String(key)) && value.contains(where: \.isNumber) &&
        (price?.matches(value: value, label: LocalQuestion.normalize(label)) ?? true)
    }
  }

  private static func fields(_ line: String, _ separator: Character) -> [String]? {
    var result = [String]()
    var cell = ""
    var quoted = false
    var closed = false
    var index = line.startIndex
    while index < line.endIndex {
      let token = line[index]
      index = line.index(after: index)
      if token == "\"" {
        if quoted {
          if index < line.endIndex && line[index] == "\"" {
            cell.append("\"")
            index = line.index(after: index)
          } else { quoted = false; closed = true }
        } else if !closed && cell.clean.isEmpty {
          quoted = true
        } else { return nil }
      } else if token == separator && !quoted {
        result.append(cell.clean)
        cell = ""
        closed = false
      } else if closed && !token.isWhitespace {
        return nil
      } else {
        cell.append(token)
      }
    }
    guard !quoted else { return nil }
    result.append(cell.clean)
    return result
  }
}
