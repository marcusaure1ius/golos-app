import Foundation

/// A request is a snapshot of the user's chosen scope. No hidden expansion from
/// an attached source to all projects, and no network access from this layer.
struct LocalQuestion: Sendable {
  let text: String
  let normalized: String
  let terms: [String]
  let literal: String?
  let withoutLiteral: String
  let namesSource: Bool
  private let sourceWords: QuestionSources
  var evidenceFocus: WorkspaceEvidenceFocus {
    WorkspaceEvidenceFocus(self, subjectRoots: sourceWords.subjectRoots)
  }
  let short: Bool
  let decisions: Bool
  let summary: Bool
  let people: Bool
  let when: Bool
  let wantsActions: Bool
  let detail: WorkspaceAnswerDetail

  init(_ text: String, short: Bool = false) {
    let normalized = Self.normalize(text)
    self.text = text
    self.normalized = normalized
    self.short = short
    var quoted: String?
    var unquoted = normalized
    var namesSource = false
    var namedToken: Int?
    for pair: (Character, Character) in [("«", "»"), ("\"", "\""), ("“", "”"), ("„", "“")] {
      guard let a = normalized.firstIndex(of: pair.0) else { continue }
      let suffix = normalized[normalized.index(after: a)...]
      if let b = suffix.firstIndex(of: pair.1) {
        let phrase = String(suffix[..<b]).clean
        if !phrase.isEmpty {
          quoted = phrase
          let prior = Self.words(String(normalized[..<a]))
          if let label = prior.last {
            namesSource = Self.meetingNouns.contains(label) || Self.recordingNouns.contains(label)
              || ["документ", "документе", "документа", "документу", "файл", "файле", "файла", "файлу",
                  "расшифровке", "расшифровка", "созвоне", "созвона", "совещании", "совещания"].contains(label)
            if namesSource { namedToken = prior.count - 1 }
          }
          unquoted = Self.normalize(normalized.replacingCharacters(in: a...b, with: " "))
          break
        }
      }
    }
    literal = quoted
    withoutLiteral = unquoted
    self.namesSource = namesSource
    decisions = Self.has(unquoted, ["решил", "решени", "договорил", "договоренност", "утверд", "согласова", "выбрал"])
    let documentOverview = Self.has(unquoted, ["документ", "файл"]) &&
      Self.has(unquoted, ["что в ", "что записано", "что написано", "что указано", "что сказано", "что содержится"])
    let requestsSummary = Self.has(unquoted, ["обзор проекта", "сводка по проекту", "обзор по проекту",
      "что известно о проекте", "что ты знаешь о проекте", "контекст проекта", "кратк", "главно", "резюме",
      "итог", "конспект", "перескаж", "саммари", "суммариз", "о чем", "содержан", "что обсужд",
      "что обсуд", "выжимк"]) || (!documentOverview && unquoted.hasPrefix("что в "))
    detail = WorkspaceAnswerDetail(question: unquoted)
    people = Self.words(unquoted).contains { ["кто", "кому", "кем", "кого"].contains($0) }
      || Self.has(unquoted, ["ответствен", "исполнител", "владелец"])
    when = Self.words(unquoted).contains { Self.timeRequests.contains($0) } ||
      Self.has(unquoted, ["к какому времени", "в какое время"])
    wantsActions = Self.has(unquoted, ["поручен", "действи", "следующ", "план действ", "сделать", "обещал", "что делать"])
    let roles = QuestionSources(unquoted, namedToken: namedToken, summary: requestsSummary || documentOverview)
    sourceWords = roles
    var unique = Set<String>()
    var words = [String]()
    let latestVersion = Self.has(normalized, ["последней версии", "последнюю версию", "актуальной версии",
                                                "текущей версии", "текущую версию"])
    let instructionSource = Self.has(normalized, ["в инструкции", "по инструкции", "из инструкции"])
    let tokens = Self.words(quoted ?? normalized)
    for (i, token) in tokens.enumerated() {
      if quoted == nil && instructionSource && token == "инструкции" { continue }
      // Treat a request to look in a source as framing, without discarding
      // the same word in a quote or a search for the verb itself.
      if quoted == nil, ["проверь", "проверьте", "посмотри", "посмотрите"].contains(token),
         i + 2 < tokens.count, ["в", "по"].contains(tokens[i + 1]),
         roles.scopes.contains(tokens[i + 2]) || tokens[i + 2] == "памяти" { continue }
      // Only disregard an auxiliary in a question about an action. A
      // literal quote, or the verb used on its own, remains searchable.
      if quoted == nil, i > 0, tokens[i - 1] == "кто", ["взялся", "взялась", "взялись"].contains(token),
         i + 1 < tokens.count, tokens[i + 1].hasSuffix("ть") { continue }
      // Do not let an infinitive ("проверить") agree with a different
      // sentence solely because "проверит" has the same stem.
      if quoted == nil && detail == .assignment && token.hasSuffix("ть") { continue }
      if quoted == nil && ((documentOverview && ["записано", "содержится"].contains(token)) ||
        (latestVersion && ["версии", "версию", "актуальной", "текущей", "текущую"].contains(token))) { continue }
      if quoted == nil && roles.scopes.contains(token) && !roles.subjects.contains(token) { continue }
      // One- and two-letter codes (S, XL, А) identify distinct rows.
      // Keep them after product labels and retain short Latin identifiers.
      let identifier = token.utf8.allSatisfy { $0 >= 97 && $0 <= 122 } ||
        (i == 1 && tokens.count == 2 && (tokens[0] == "а" || tokens[0] == "и")) ||
        (i > 0 && ["тариф", "тарифа", "тарифу", "план", "пакет", "марка", "артикул"].contains(tokens[i - 1])
        && !["в", "на", "из", "за", "по", "для", "стоит"].contains(token))
      if quoted == nil && !identifier && !roles.subjects.contains(token) && (Self.noise.contains(token) || (token.count < 3 && !token.contains(where: \.isNumber)
          && token != "ии" && token != "ml" && token != "ai")) { continue }
      let word = Self.root(token)
      if unique.insert(word).inserted { words.append(word) }
      if words.count == 18 { break }
    }
    terms = words
    summary = quoted == nil && (requestsSummary || documentOverview) && words.isEmpty
  }

  /// A title locates an already selected source. It must never become
  /// a search term inside that source or determine the requested detail.
  func focused(on targets: [Attachment]) -> Self {
    guard targets.count == 1, let target = targets.first else { return self }
    if let literal {
      guard namesSource, refersToMeeting != refersToDocument,
            !Self.has(normalized, ["по слову", "по фразе", "найди фразу", "цитату", "содержит"]),
            (target.kind == .meeting ? refersToMeeting : refersToDocument),
            [target.name, target.document?.filename, target.document?.title].compactMap({ $0 })
              .contains(where: { Self.normalize($0) == literal }) else { return self }
      return Self(withoutLiteral, short: short)
    }
    guard let file = target.document, refersToDocument else { return self }
    for name in [file.filename, file.title] {
      let title = NSRegularExpression.escapedPattern(for: Self.normalize(name))
      guard !title.isEmpty else { continue }
      let body = normalized.replacingOccurrences(of: #"(?<![\p{L}\p{N}])"# + title + #"(?![\p{L}\p{N}])"#,
                                                 with: " ", options: .regularExpression)
      if body != normalized {
        let result = Self(body, short: short)
        if !result.terms.isEmpty || result.summary { return result }
      }
    }
    return self
  }

  var refersToMeeting: Bool { sourceWords.meeting }

  static let meetingNouns: Set<String> = [
    "встреча", "встречи", "встрече", "встречу", "встречей", "встреч", "встречам", "встречах", "встречами"
  ]

  static let recordingNouns = Set(["", "аудио", "видео"].flatMap { prefix in
    ["запись", "записи", "записей", "записью", "записями", "записях", "записям"].map { prefix + $0 }
  })

  var refersToDocument: Bool { sourceWords.document }

  var material: WorkspaceSourceKind? {
    let meeting = refersToMeeting
    guard meeting != refersToDocument else { return nil }
    return meeting ? .meeting : .document
  }

  var latestMeeting: Bool {
    Self.has(withoutLiteral, ["последн", "свежей", "самой новой"]) &&
      refersToMeeting
  }

  var pricing: Bool {
    detail == .amount || detail == .paymentAmount ||
      Self.has(withoutLiteral, ["сколько стоит", "сколько стоят", "стоить", "цена", "цену", "по какой цене", "стоимост", "бюджет"])
  }

  var lookupText: String? {
    // Keep the original terms first. FTS5 admits at most 20 tokens,
    // including expansions, and treats them as alternatives.
    let extra = literal == nil ? terms.compactMap(Self.alternateRoot) + detail.synonyms : []
    let key = (terms + extra).prefix(20).joined(separator: " ")
    if !key.isEmpty { return String(key.prefix(250)) }
    if pricing { return "стоим тариф цена рубл" }
    if decisions { return "решил договор согласова утверд" }
    if wantsActions || people { return "поруч ответств подготов провер сдела" }
    if when { return "срок дата дедлайн" }
    return nil
  }

  static func has(_ text: String, _ markers: [String]) -> Bool {
    markers.contains { text.contains($0) }
  }

  static func normalize(_ value: String) -> String {
    value.lowercased().replacingOccurrences(of: "ё", with: "е")
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// Never accept a prefix of a serial number, or half of a quoted word.
  /// The same predicate is used to choose the passage and its sentence.
  static func containsPhrase(_ phrase: String, in body: String) -> Bool {
    guard !phrase.isEmpty else { return false }
    var start = body.startIndex
    while let match = body.range(of: phrase, options: .literal, range: start..<body.endIndex) {
      let left = match.lowerBound == body.startIndex || !body[body.index(before: match.lowerBound)].isWordUnit
      let right = match.upperBound == body.endIndex || !body[match.upperBound].isWordUnit
      if left && right { return true }
      start = body.index(after: match.lowerBound)
    }
    return false
  }

  static func words(_ text: String) -> [String] {
    text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }

  /// Short Cyrillic inflections only. Keep identifiers, numbers and Latin
  /// tokens intact. The result is also usable as a safe FTS5 prefix.
  static func root(_ token: String) -> String {
    guard token.count >= 5, token.allSatisfy({ $0 >= "а" && $0 <= "я" }) else { return token }
    // Keep the actual word as the FTS key. Nouns such as "зимой"
    // can share an adjective ending, and must stay searchable verbatim.
    if token.count == 6, shortModifier(token) != nil { return token }
    for suffix in endings where token.hasSuffix(suffix) && token.count - suffix.count >= 4 {
      return String(token.dropLast(suffix.count))
    }
    return token
  }

  /// The vowel in -ец disappears before an inflection («образец»,
  /// «образца»). Keep the whole stem, so that stripping an ending cannot
  /// make «образ» an answer. Quoted phrases are still checked verbatim.
  static func alternateRoot(_ word: String) -> String? {
    guard word.hasSuffix("ц"), word.count >= 5,
          word.allSatisfy({ $0 >= "а" && $0 <= "я" }) else { return nil }
    let full = word.hasSuffix("ец")
    let stem = word.dropLast(full ? 2 : 1)
    guard stem.count >= 4, let last = stem.last, "бвгджзклмнпрстфхцчшщ".contains(last) else { return nil }
    return stem + (full ? "ц" : "ец")
  }

  /// A three-letter adjective stem is unsafe for prefix matching. Compare
  /// complete inflections instead ("новому" and "новый", never "новогодний").
  static func shortModifier(_ token: String) -> String? {
    guard (5...6).contains(token.count), shortEndings.contains(String(token.dropFirst(3))),
          token.prefix(3).allSatisfy({ $0 >= "а" && $0 <= "я" }) else { return nil }
    return String(token.prefix(3))
  }
  private static let shortEndings: Set<String> = [
    "ый", "ого", "ому", "ым", "ом", "ая", "ой", "ую", "ое", "ые", "ых", "ыми"
  ]

  private static let endings = [
    "иями", "ами", "ями", "ыми", "ими", "его", "ого", "ему", "ому", "ией", "иях", "ию", "ия", "ий", "ие", "ии",
    "ая", "ое", "ые", "ый", "ую", "ой", "ей", "ом", "ем", "ых", "их", "ым", "им", "ов", "ев", "ам", "ям",
    "ах", "ях", "а", "я", "е", "ы", "и", "у", "ю", "о", "ь",
  ]
  private static let timeRequests: Set<String> = [
    "когда", "срок", "сроку", "сроки", "срока", "сроком", "дату", "дата", "даты", "дате",
    "дедлайн", "дедлайна", "дедлайну", "числу", "числа"
  ]
  private static let noise = Set("""
    именно конкретно таки нам должны должен должна какому одним один одной вроде числа числу разница между отличия отличается
    напомни решениях решениями решению последнем был давай обещал сроку
    скажи скажите напомните уточните будьте будешь можете прошу спасибо
    где куда чего чем как какой какие какого какая какую каких каком почему сколько что кто когда чей кому кем
    кто-то чего это этот этой этом эти этих нашу наш наших нас мой мои мне есть была были будет для над под или
    еще как раз там тут про при вот это его нее все они них без очень можно мне тебе себе сам так надо ли эту
    чем том тот указан указана указано сказано говорится написано известно найти найди поиск ищи покажи выведи
    поищи поищите выясни выясните
    назови назовите дай расскажи объясни сообщи уточни сделать сделай подготовь составь выпиши приведи укажи помоги подскажи пожалуйста можешь
    покажите найдите подскажите выдели фраза фразу слово слову текст слова теме тему названию насчет поводу
    проекта проект проекте проектом проекту источники источник источника источниках материал материалы материала материалах
    файле файл файла файлы файлах документ документы документа документе документах из документации приложении
    прикрепленном приложенном встречи встреча встречах встречу встрече встреч последней последнюю последнего последний
    свежей созвоне созвона созвон совещание совещании записи запись расшифровке расшифровка расшифровки диалоге
    сказали расскажите увидели слышали выделили сказано касательно
    договорились решение решения решили решили утвердили согласовали было обсудили обсуждали сделали выбрали
    итоги итог резюме саммари кратко вкратце коротко перескажи конспект выжимку содержание главное основное
    краткое краткую краткий короткую короткое короткий сжато основную основные ключевые тезисы
    приложенного прикрепленного выбранного прикрепленные выбранные выбранных приложенных
    стоит стоят стоить цене цена стоимость какова каков сколько
    срок сроки когда дедлайн ответственный отвечает исполнитель сделает действия сделать дальше следующие задачи
    задач задача задачу задаче планах открытые открыты готовы работу списком список перечисли важное важного
    """.split(whereSeparator: \.isWhitespace).map(String.init))
}

private extension Character {
  var isWordUnit: Bool { isLetter || isNumber }
}

struct LocalAnswer {
  var text: String
  var sources: [Attachment] = []
  var note: String?
  var proposedTask: TaskDraft?
  /// Editable title for an explicit follow-up, never a task creation request.
  var reviewTaskTitle: String?
  var memoryProjectID: UUID?
  /// Only set by paths that wrap literal source lines with quote(_:).
  var hasExcerptMarkup = false
}

struct Evidence {
  let link: Attachment
  let title: String
  let text: String
  var semantic = false
  var semanticLead = false
  var selected = false
  var rank = 0
}

/// Deterministic extractive answers. Ranking may find a potentially relevant
/// passage; only an actual quote is surfaced, never an inferred commitment.
enum LocalAnswerEngine {
  struct Selection {
    var source: Evidence
    var score: Int
    var ordinal: Int
    var body: String
    var partial = false
  }

  // Labels alone do not distinguish the requested code, rate or ticket
  // from every other one in the project.
  private static let labels: Set<String> = ["код", "кода", "кодов", "номер", "идентификатор", "тариф", "артикул"]

  static let decisionTerms = ["решили", "решено", "решение", "решаем", "договорил", "согласовал",
                              "согласован", "утвержд", "утвердил", "выбрали", "принимаем", "принят"]
  static let actionTerms = ["подготов", "переда", "поручи", "провер", "сдела", "пришл", "собер",
                            "ответствен", "обеща", "возьм", "задач", "назнач", "обновл", "уточн"]
  static let deadlineTerms = ["до ", "срок", "дедлайн", "завтра", "сегодня", "понедель", "вторник",
                             "среду", "четверг", "пятниц", "суббот", "воскресен", "январ", "феврал", "март",
                             "апрел", "мая", "июня", "июля", "август", "сентябр", "октябр", "ноябр", "декабр"]

  static func rank(_ query: LocalQuestion, items: [Evidence], limit: Int) -> [Selection] {
    let literal = query.literal
    let material = query.material
    let evidenceFocus = query.evidenceFocus
    var result: [Selection] = []
    let exactWords = query.terms.filter { $0.contains(where: \.isNumber) }
    for (i, item) in items.enumerated() {
      if Task.isCancelled { return [] }
      // One explicitly requested source type wins. Comparisons and explicit
      // attachments retain both kinds, including tasks with linked materials.
      if !item.selected {
        if material == .meeting && item.link.kind != .meeting { continue }
        if material == .document && item.link.kind != .doc && item.link.kind != .file { continue }
      }
      let lower = LocalQuestion.normalize(item.text)
      guard !lower.isEmpty else { continue }
      let title = LocalQuestion.normalize(item.title)
      if let literal, !LocalQuestion.containsPhrase(literal, in: lower) &&
          !LocalQuestion.containsPhrase(literal, in: title) { continue }
      let words = Set(LocalQuestion.words(lower))
      let titleWords = Set(LocalQuestion.words(title))
      if !exactWords.allSatisfy({ words.contains($0) || titleWords.contains($0) }) { continue }
      if query.pricing, let keys = tableKeys(query, item: item), !keys.isEmpty,
         !keys.contains(where: { matches($0, in: words) }) { continue }
      let found = query.terms.filter { matches($0, in: words) }
      let named = query.terms.filter { matches($0, in: titleWords) }
      let supportsAlias = literal == nil && query.detail.synonyms.contains { matches($0, in: words) }
      let overlap = Set(found + named).count + (supportsAlias ? 1 : 0)
      let decision = LocalQuestion.has(lower, decisionTerms)
      let action = LocalQuestion.has(lower, actionTerms)
      let deadline = LocalQuestion.has(lower, deadlineTerms)
      let money = LocalQuestion.has(lower, priceTerms)
      let relevant = (query.decisions && decision) || (query.wantsActions && action)
        || (query.people && action) || (query.when && (deadline || action)) || (query.pricing && money)
      let full = LocalQuestion.containsPhrase(literal ?? query.normalized, in: lower)
      if !full && !query.terms.isEmpty {
        // Nearest neighbours alone are not evidence, especially for
        // an absent product/price. A distinct paraphrase is shown only as
        // a related quotation, never as a confirmed answer.
        let paraphrase = item.semanticLead && literal == nil && !query.pricing && exactWords.isEmpty
        guard overlap > 0 || paraphrase else { continue }
        if !paraphrase, query.terms.contains(where: { !labels.contains($0) }),
           !supportsAlias && Set(found + named).isSubset(of: labels) { continue }
        if query.terms.count >= 4 && overlap < 2 && !paraphrase { continue }
      } else if !full && query.terms.isEmpty {
        guard relevant || (query.summary && !query.decisions) ||
                (item.selected && !query.decisions && !query.when && !query.people && !query.wantsActions) else { continue }
      }
      let score = (full ? 110 : 0) + (relevant ? 30 : 0) + (item.selected ? 12 : 0)
        + (item.semantic ? 8 : 0) + 14 * found.count + 6 * named.count
        + (query.summary && (decision || action || deadline) ? 14 : 0)
        + (query.terms.count > 1 && overlap == query.terms.count ? 24 : 0)
        - min(8, item.rank)
      let partial = (query.decisions && !decision) || (overlap == 0 && item.semantic && !query.terms.isEmpty)
        || (!query.summary && !full && found.isEmpty && overlap < query.terms.count)
      let focused = focusedText(of: item, query: query, focus: evidenceFocus)
      guard !focused.isEmpty else { continue }
      let excerpt = clip(focused, query: query, length: query.short ? 220 : 480)
      result.append(Selection(source: item, score: score, ordinal: i, body: excerpt, partial: partial))
      if result.count > 96 { result = Array(result.sorted(by: better).prefix(24)) }
    }
    var seen = [Attachment.Identity: Set<String>]()
    var out = [Selection]()
    for item in result.sorted(by: better) {
      let key = item.source.link.identity
      guard seen[key, default: []].count < (query.summary ? 4 : 2),
            seen[key, default: []].insert(LocalQuestion.normalize(item.body)).inserted else { continue }
      out.append(item)
      if out.count >= limit { break }
    }
    return out
  }

  private static func better(_ lhs: Selection, _ rhs: Selection) -> Bool {
    if lhs.partial != rhs.partial { return !lhs.partial }
    return lhs.score == rhs.score ? lhs.ordinal < rhs.ordinal : lhs.score > rhs.score
  }

  static func clip(_ text: String, query: LocalQuestion, length: Int) -> String {
    let clean = text.clean
    guard clean.count > length else { return clean }
    let terms = [query.literal ?? query.normalized] + query.terms +
      (query.decisions ? decisionTerms : []) + (query.people ? actionTerms : []) + (query.when ? deadlineTerms : [])
    let found = terms.lazy.compactMap { token in
      clean.range(of: token, options: [.caseInsensitive, .diacriticInsensitive])?.lowerBound
    }.first ?? clean.startIndex
    let start = clean.index(found, offsetBy: -length / 3, limitedBy: clean.startIndex) ?? clean.startIndex
    let end = clean.index(start, offsetBy: length, limitedBy: clean.endIndex) ?? clean.endIndex
    return (start > clean.startIndex ? "…" : "") + clean[start..<end].cleanString + (end < clean.endIndex ? "…" : "")
  }

  static func paragraphs(_ text: String) -> [String] {
    slices(text).map(String.init)
  }

  static func slices(_ text: String) -> [Substring] {
    var chunks = [Substring]()
    for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
      var rest = line
      while !rest.isEmpty {
        if Task.isCancelled { return [] }
        let end = rest.index(rest.startIndex, offsetBy: 1100, limitedBy: rest.endIndex) ?? rest.endIndex
        chunks.append(rest[..<end])
        if end == rest.endIndex { break }
        rest = rest[rest.index(end, offsetBy: -120)...]
      }
    }
    return chunks
  }

  static func quote(_ value: String) -> String {
    let body = value.replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: "\n> ")
    return "> " + body
  }

  /// A preceding topic and a later decision are separately citable evidence.
  /// Never join them into one statement, or attribute a date to the topic.
  /// Only the original ordered transcript of a single attachment is eligible.
  static func adjacentContext(for query: LocalQuestion, hits: [Selection], transcript: [Evidence]) -> LocalAnswer? {
    guard query.decisions, query.detail == .general, query.literal == nil,
          !query.people, !query.when, !query.pricing, !query.wantsActions,
          query.terms.count == 1, let subject = query.terms.first, subject.count >= 4,
          !subject.contains(where: \.isNumber),
          hits.count == 1, let topic = hits.first, topic.partial,
          let id = topic.source.link.recordingID, topic.source.selected,
          matches(subject, in: Set(LocalQuestion.words(LocalQuestion.normalize(topic.source.title)))),
          matches(subject, in: Set(LocalQuestion.words(LocalQuestion.normalize(topic.body)))),
          LocalQuestion.has(LocalQuestion.normalize(topic.body), ["обсудили", "обсуждали", "рассмотрели"]),
          transcript.indices.contains(topic.ordinal + 1),
          transcript[topic.ordinal].link == topic.source.link else { return nil }
    let next = transcript[topic.ordinal + 1]
    guard next.selected, next.link.recordingID == id,
          topic.source.link.transcriptRevision == next.link.transcriptRevision,
          let begin = topic.source.link.segmentKey?.split(separator: "#").first.flatMap({ Double($0) }),
          let end = next.link.segmentKey?.split(separator: "#").first.flatMap({ Double($0) }),
          begin >= 0, (0...60).contains(end - begin),
          let speech = next.text.range(of: " — ").map({ String(next.text[$0.upperBound...]) }),
          ["решили ", "решено ", "договорились ", "согласовали ", "утвердили "].contains(where: LocalQuestion.normalize(speech).hasPrefix),
          !speech.contains("?") else { return nil }
    // Preserve the qualification in copies, quotes, task drafts and restored chats.
    let text = "Связь решения с темой прямо не подтверждена. Проверь обе реплики.\n\n"
      + "**Обсуждение**\n\n" + quote(topic.body) + "\n\n**Следующая реплика**\n\n"
      + quote(clip(next.text, query: query, length: query.short ? 220 : 480))
    // A decision inferred from proximity needs verification. Do not turn a
    // quoted promise into an assignment, or use the warning as a title.
    let words = LocalQuestion.words(query.text)
    var title = "Уточнить решение по итогам встречи"
    if let last = words.last, last.count <= 64, words.dropLast().last?.lowercased() == "по",
       LocalQuestion.root(LocalQuestion.normalize(last)) == subject {
      title = "Уточнить решение по \(last)"
    }
    return LocalAnswer(text: text, sources: [topic.source.link, next.link], reviewTaskTitle: title,
                       hasExcerptMarkup: true)
  }

  static func answer(_ hits: [Selection], files: [Attachment], note: String? = nil) -> LocalAnswer {
    var sources = [Attachment](), parts = [String]()
    let counts = Dictionary(grouping: hits, by: { $0.source.title })
    for (offset, item) in hits.enumerated() {
      var ref = item.source.link
      if let document = ref.document, ref.segmentKey != nil {
        ref.documentHighlight = DocumentHighlight(in: item.source.text, excerpt: item.body, filename: document.filename)
      }
      let title = (counts[item.source.title]?.count ?? 1) > 1 ? "\(item.source.title) · \(offset+1)" : item.source.title
      let header = item.partial ? "Похожий фрагмент" : title
      let heading = hits.count > 1 || item.partial ? "**" + header + "**\n\n" : ""
      if let table = tableHeader(item.source), table.line != item.body, table.cells(item.body) != nil {
        parts.append(heading + quote(table.line + "\n" + item.body))
      } else {
        parts.append(heading + quote(item.body))
      }
      if !sources.contains(ref) && !files.contains(ref) { sources.append(ref) }
    }
    return LocalAnswer(text: parts.joined(separator: "\n\n"), sources: sources, note: note,
                       hasExcerptMarkup: true)
  }
}

private extension Substring {
  var cleanString: String { String(self).clean }
}
