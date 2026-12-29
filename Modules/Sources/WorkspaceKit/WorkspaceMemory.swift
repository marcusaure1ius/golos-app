import Foundation
import CryptoKit

/// The host validates all revisions, ancestry and conflicts before exposing a
/// claim. These values are local only. They cannot become generation inputs.
public struct WorkspaceMemory: Sendable {
  public enum Kind: String, Sendable, CaseIterable, Hashable {
    case decision, agreement, deadline, openQuestion, completionClaim, promise, risk

    var label: String {
      switch self {
      case .decision: "Решение"
      case .agreement: "Договорённость"
      case .deadline: "Срок"
      case .promise: "Обещание"
      case .risk: "Риск"
      case .openQuestion: "Открытый вопрос"
      case .completionClaim: "Сообщение о выполнении"
      }
    }
  }

  public struct Fact: Sendable {
    public let kind: Kind
    public let text: String
    public let sources: [WorkspaceMatch]
    public let manual: Bool
    public let participants: [String]
    public let version: Int64?
    public let recordedAt: Date?
    public let qualifications: [String]
    public init(kind: Kind, text: String, sources: [WorkspaceMatch], manual: Bool,
                qualifications: [String] = [], participants: [String] = [], version: Int64? = nil,
                recordedAt: Date? = nil) {
      self.participants = participants
      self.version = version
      self.recordedAt = recordedAt
      self.kind = kind
      self.text = text
      self.sources = sources
      self.manual = manual
      self.qualifications = qualifications
    }
  }

  /// A withdrawn assertion can still appear in a historical transcript. Keep
  /// just the locators so fallback search cannot publish it as a new decision.
  public enum WithdrawnSource: Sendable, Hashable {
    case document(id: UUID, version: UUID, fragment: String)
    case recording(id: String, start: Double?, digest: String)

    func covers(_ link: Attachment) -> Bool {
      switch self {
      case let .document(id, version, fragment):
        return link.document?.id == id && link.document?.version == version && link.segmentKey == fragment
      case let .recording(id, start, digest):
        guard link.recordingID == id else { return false }
        if let actual = link.recordingDigest, actual != digest { return false }
        guard let start, let key = link.segmentKey?.split(separator: "#").first,
              let time = Double(key), time.isFinite else { return true }
        return abs(time - start) < 0.0001
      }
    }
  }

  public struct Snapshot: Sendable {
    public let current: [Fact]
    public let conflicts: [Conflict]
    public let revision: String?
    public let omitted: Bool
    public let limited: Bool
    public let withdrawn: Set<WithdrawnSource>
    public init(current: [Fact], omitted: Bool = false, limited: Bool = false,
                withdrawn: Set<WithdrawnSource> = [], conflicts: [Conflict] = [], revision: String? = nil) {
      self.revision = revision
      self.withdrawn = withdrawn
      var pairs = conflicts
      var contested = Set<Int>()
      // Also compare independent manual notes, which intentionally never
      // share a database slot. Ownership is checked again before rendering.
      let indices = current.indices.prefix(50)
      for i in indices where [.decision, .agreement, .promise].contains(current[i].kind) {
        for j in indices where i < j && current[i].kind == current[j].kind &&
            current[i].qualifications == current[j].qualifications &&
            Set(current[i].sources.compactMap(\.ownerID)) == Set(current[j].sources.compactMap(\.ownerID)) {
          if WorkspaceMemory.inconsistent(current[i].text, current[j].text) {
            pairs.append(.init(current[i], current[j]))
            contested.formUnion([i,j])
          }
        }
      }
      self.conflicts = pairs
      self.current = current.indices.compactMap { contested.contains($0) ? nil : current[$0] }
      self.omitted = omitted
      self.limited = limited
    }
  }

  public enum Source: Hashable, Sendable {
    case document(WorkspaceDocument, fragment: String)
    case recording(id: String, start: Double, lineDigest: String, fragment: String? = nil)
  }
  public enum Result: Sendable, Equatable { case saved, alreadyInHistory }

  /// No data leaves the app. The host pins the exact fragment at preview and
  /// re-checks both bytes and ownership when the user submits an edited note.
  public struct Preview: Sendable {
    public let text: String
    public let location: String
    public let fragments: [String]
    public let commit: @Sendable (Kind, String) async throws -> Result
    public init(text: String, location: String, fragments: [String] = [],
                commit: @escaping @Sendable (Kind, String) async throws -> Result) {
      self.text = text
      self.location = location
      self.fragments = fragments
      self.commit = commit
    }
  }

  public static func lineDigest(_ text: String) -> String {
    let quote = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return Data(SHA256.hash(data: Data(quote.utf8))).base64EncodedString()
  }

  public typealias Prepare = @Sendable (UUID, Source) async throws -> Preview
  let prepare: Prepare?
  let currentRevision: (@Sendable () async throws -> String)?
  let read: @Sendable (UUID) async throws -> Snapshot
  public init(prepare: Prepare? = nil,
              currentRevision: (@Sendable () async throws -> String)? = nil, read: @escaping @Sendable (UUID) async throws -> Snapshot) {
    self.currentRevision = currentRevision
    self.prepare = prepare
    self.read = read
  }
}

extension LocalQuestion {
  var memoryOnly: Bool {
    Self.has(normalized, ["память проекта", "памяти проекта", "память по проекту", "памяти по проекту"])
  }

  var asksProjectMemory: Bool {
    guard !refersToDocument else { return false }
    if memoryOnly { return true }
    guard literal == nil, !refersToMeeting else { return false }
    if decisions && !people && !wantsActions { return true }
    return Self.has(normalized, [
      "о чем договорились по проекту", "что решили по проекту", "что мы решили по проекту",
      "что известно о проекте", "что ты знаешь о проекте", "обзор проекта", "сводка по проекту",
      "обзор по проекту", "контекст проекта", "решения по проекту", "решения проекта",
      "риски проекта", "риски по проекту", "обещания по проекту", "обещания проекта", "открытые вопросы проекта", "договоренности по проекту", "сроки по проекту", "сроки проекта"
    ])
  }

  private static let memoryGrammar = Set(words("""
    проект проекту проекта память памяти обзор сводка контекст хранится сохранено сохранили внесено
    знаешь известно запомнил решения решили договорились договоренности сроки дата числа
    риски риск обещания обещали обещал дедлайн даты когда открытые вопросы вопрос осталось остались выполнено выполнили выполнении завершено
    актуальные записано говорят нам него сейчас данным нашей нового последняя
    """).map(root))

  // Conditions are part of a claim. "для production" must not match a
  // staging decision just because both refer to the very same source.
  var comparesMemoryWithSources: Bool {
    withoutLiteral.contains("памят") &&
      Self.has(withoutLiteral, ["источник", "материал"]) &&
      Self.has(withoutLiteral, ["сверь", "свери", "сравн", "сопостав", "проверь"])
  }

  private static let comparisonGrammar = Set(words("""
    сравни сравнить проверь проверить сверь сверить сопоставь сопоставить источники источниками источникам
    первоисточник первоисточниками первоисточникам материалы материалами материалам запись записи
    """).map(root))

  var memoryTerms: [String] {
    let comparison = comparesMemoryWithSources
    return terms.filter { !Self.memoryGrammar.contains($0) && !(comparison && Self.comparisonGrammar.contains($0)) }
  }
  func fitsMemoryTopic(_ text: String) -> Bool {
    let normalized = Self.normalize(text)
    if let literal { return normalized.contains(literal) }
    let words = Set(Self.words(normalized))
    return memoryTerms.allSatisfy { term in
      if term.unicodeScalars.allSatisfy({ $0.isASCII }) { return words.contains(term) }
      return LocalAnswerEngine.matches(term, in: words)
    }
  }

  func wantsFact(_ fact: WorkspaceMemory.Fact) -> Bool {
    let date = when || Self.has(normalized, ["даты", "сроки"])
    let questions = Self.has(normalized, ["вопрос", "не решено"])
    let completion = Self.has(normalized, ["выполн", "заверш", "сделано"])
    let decision = decisions && (!date || Self.has(normalized, ["решения и", "договоренности и"]))
    let risk = Self.has(normalized, ["риск"])
    let promise = Self.has(normalized, ["обещан", "обещал"])
    if date || questions || completion || decision || risk || promise {
      switch fact.kind {
      case .decision, .agreement: guard decision else { return false }
      case .risk: guard risk else { return false }
      case .promise: guard promise else { return false }
      case .openQuestion: guard questions else { return false }
      case .deadline: guard date else { return false }
      case .completionClaim: guard completion else { return false }
      }
    }
    return fitsMemoryTopic(([fact.text] + fact.qualifications).joined(separator: " "))
  }
}

extension Model {
  func memoryAnswer(_ turn: Turn, notices: inout [String],
                    withdrawn: inout Set<WorkspaceMemory.WithdrawnSource>) async throws -> LocalAnswer? {
    guard !turn.selected, turn.scope == "Весь проект", linked, !demo, turn.query.asksProjectMemory,
          let memory = knowledge?.memory else { return nil }
    let id = uid
    let snapshot: WorkspaceMemory.Snapshot
    do { snapshot = try await memory.read(id) }
    catch is CancellationError { throw CancellationError() }
    catch {
      try Task.checkCancellation()
      guard id == uid, linked else { throw LocalReadError.sourceUnavailable }
      return .init(text: "Не удалось проверить память проекта. Попробуй ещё раз.",
                   note: "Чтобы найти исходные слова, задай вопрос по конкретной встрече или документу.",
                   memoryProjectID: id)
    }
    try Task.checkCancellation()
    guard uid == id, linked else { throw LocalReadError.sourceUnavailable }
    withdrawn = snapshot.withdrawn
    if let conflict = conflictAnswer(snapshot, for: turn.query) { return conflict }
    var sources = [Attachment]()
    var lines = [(String, [String])]()
    var omitted = snapshot.omitted || !snapshot.conflicts.isEmpty
    var limited = snapshot.limited
    let limit = turn.query.short ? 2 : 6
    for item in snapshot.current where turn.query.wantsFact(item) {
      guard lines.count < limit else { limited = true; break }
      // A partial set of citations or a route through a different project
      // cannot justify presenting this fact as part of the current project.
      guard !item.text.clean.isEmpty, !item.sources.isEmpty,
            item.sources.allSatisfy({ $0.ownerID == id }) else { omitted = true; continue }
      let links = item.sources.compactMap(resolve)
      guard links.count == item.sources.count else { omitted = true; continue }
      guard Set(sources + links).count <= 10 else { limited = true; continue }
      var indices = [String]()
      for link in links {
        if !sources.contains(link) { sources.append(link) }
        if let i = sources.firstIndex(of: link) { indices.append(String(i + 1)) }
      }
      let label = item.kind.label + (item.manual ? " · вручную" : "")
      let fields = [item.text] + item.qualifications + item.participants
      var claim = fields.map(Self.memoryText).joined(separator: " · ")
      if item.kind == .completionClaim { claim += " (статус задачи не проверен)" }
      lines.append(("- **\(label)** — \(claim)", indices))
    }
    var notes = [String]()
    if omitted { notes.append("Пропустил сведения, которые устарели, противоречат друг другу или потеряли источник.") }
    if limited { notes.append("Показана часть сведений. Остальные доступны в памяти проекта.") }
    if lines.isEmpty {
      // An unavailable/truncated set of current heads cannot rule out an
      // explicit correction. In that case raw transcripts are historical only.
      guard turn.query.memoryOnly || omitted || limited else {
        if !withdrawn.isEmpty { notices.append("Исключил цитаты из исправленных и отменённых записей.") }
        return nil
      }
      let text: String
      if omitted || limited { text = "В памяти проекта нет проверенных сведений по этому вопросу." }
      else if !withdrawn.isEmpty { text = "Актуальных записей по этому вопросу нет. Предыдущие версии доступны в истории." }
      else { text = "В памяти проекта пока нет записей по этому вопросу." }
      return .init(text: text, note: notes.isEmpty ? nil : notes.joined(separator: " "), memoryProjectID: id)
    }
    let body = lines.map { text, indices in
      sources.count > 1 ? text + " [\(indices.joined(separator: ", "))]" : text
    }
    return .init(text: "Из памяти проекта «\(Self.memoryText(name))»\n\n" + body.joined(separator: "\n"),
                 sources: sources, note: notes.isEmpty ? nil : notes.joined(separator: " "), memoryProjectID: id)
  }

  // Saved text is data even if a source contains links or Markdown syntax.
  private static func memoryText(_ value: String) -> String {
    let line = value.clean.split(whereSeparator: \.isNewline).joined(separator: " ")
    return line.reduce(into: "") { result, c in
      if "\\*_~`[]<>|".contains(c) { result.append("\\") }
      result.append(c)
    }
  }
}
