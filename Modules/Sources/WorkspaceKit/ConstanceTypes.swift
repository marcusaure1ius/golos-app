import Foundation
import CryptoKit

/// The credential store belongs to the active app profile. Its account
/// string is always derived from a project, an exact origin and an environment.
public struct WorkspaceConstance {
  let read: @MainActor (String) throws -> Data?
  let write: @MainActor (Data?, String) throws -> Void
  public init(read: @escaping @MainActor (String) throws -> Data?,
              write: @escaping @MainActor (Data?, String) throws -> Void) {
    self.read = read
    self.write = write
  }
}

enum ConstanceProblem: Error, LocalizedError, Equatable {
  case restricted, address, permission, unavailable, invalid, mapping, changed, keychain, saving, uncertain, duplicate, date
  var errorDescription: String? {
    switch self {
    case .restricted: "Проверь доступ к материалам задачи и разрешения всех проектов. Для материалов «Только на Mac» отправка закрыта."
    case .address: "Укажи HTTPS-адрес Constance без параметров. HTTP доступен только на этом Mac."
    case .permission: "Constance отклонил ключ или сессия истекла. Проверь доступ и введи новый ключ."
    case .unavailable: "Constance недоступен. Локальные изменения сохранены. Повтори проверку после подключения."
    case .invalid: "Ответ Constance не прошёл проверку. Данные проекта сохранены без изменений."
    case .mapping: "Проверь колонки и их соответствие статусам. Последняя колонка должна завершать задачу."
    case .changed: "Версия задачи или проекта изменилась. Сверь обе версии ещё раз."
    case .keychain: "Не удалось получить доступ к Связке ключей на этом Mac."
    case .saving: "Не удалось сохранить состояние синхронизации. Проверь доступ к папке приложения."
    case .uncertain: "Нет подтверждения от Constance. Проверь доску повторно. Новую копию Голос не отправит."
    case .duplicate: "На доске несколько карточек с одним идентификатором Голоса. Проверь их в Constance."
    case .date: "Проверь срок задачи. Нужна дата или «Без срока»."
    }
  }
}

struct ConstanceEndpoint: Hashable, Codable, Sendable {
  let url: URL
  init(_ address: String) throws {
    let raw = address.clean
    guard let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
          ["", "/", "/api/mcp", "/api/mcp/", "/api/mcp/mcp", "/api/mcp/mcp/"].contains(parts.percentEncodedPath),
          let safe = try? ModelEndpoint(raw) else { throw ConstanceProblem.address }
    guard var origin = URLComponents(url: safe.base, resolvingAgainstBaseURL: false) else { throw ConstanceProblem.address }
    origin.path = "/api/mcp/mcp"
    guard let result = origin.url else { throw ConstanceProblem.address }
    url = result
  }
  init(from decoder: Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }
  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(url.absoluteString)
  }
}

struct ConstanceEnvironment: Codable, Hashable, Identifiable, Sendable {
  let id: UUID
  let name: String
}

struct ConstanceColumn: Codable, Hashable, Identifiable, Sendable {
  let id: UUID
  let environmentId: UUID
  let title: String
  let position: Int
}

struct ConstanceMap: Codable, Equatable, Sendable {
  var inbound: [UUID:Stage]
  var outbound: [Stage:UUID]

  init(_ columns: [ConstanceColumn]) {
    inbound = [:]
    outbound = [:]
    let order = columns.sorted { $0.position < $1.position }
    for (i, column) in order.enumerated() {
      let stage: Stage = i == order.count - 1 ? .done : i == 0 ? .planned : .doing
      inbound[column.id] = stage
      if outbound[stage] == nil { outbound[stage] = column.id }
    }
  }

  mutating func assign(_ column: UUID, stage: Stage) {
    if let old = inbound[column], outbound[old] == column {
      outbound[old] = inbound.first { $0.key != column && $0.value == old }?.key
    }
    inbound[column] = stage
    if outbound[stage] == nil { outbound[stage] = column }
  }

  func check(_ columns: [ConstanceColumn]) throws {
    guard !columns.isEmpty, Set(columns.map(\.id)) == Set(inbound.keys),
          let last = columns.max(by: { $0.position < $1.position }),
          inbound[last.id] == .done, columns.allSatisfy({ ($0.id == last.id) == (inbound[$0.id] == .done) }),
          outbound.allSatisfy({ inbound[$0.value] == $0.key }),
          Set(outbound.keys) == Set(inbound.values) else { throw ConstanceProblem.mapping }
  }
}

struct ConstanceCard: Codable, Equatable, Identifiable, Sendable {
  var id: UUID
  var columnId: UUID
  var title: String
  var description: String?
  var plannedDate: String?
  var updatedAt: String
  var completedAt: String?

  var metadata: (note: String, assignee: String, marker: UUID?) {
    let raw = description ?? ""
    var lines = raw.components(separatedBy: "\n")
    var marker: UUID?
    let prefix = "[Голос · "
    if let last = lines.last, last.hasPrefix(prefix), last.hasSuffix("]"),
       let id = UUID(uuidString: String(last.dropFirst(prefix.count).dropLast())) {
      marker = id
      lines.removeLast()
    }
    var who = ConstanceFields.unassigned
    let label = "Исполнитель (Голос) · "
    if let last = lines.last, last.hasPrefix(label), last.count > label.count {
      who = String(last.dropFirst(label.count))
      lines.removeLast()
    }
    if lines.last == "", lines.count > 1, marker != nil || who != ConstanceFields.unassigned { lines.removeLast() }
    return (lines.joined(separator: "\n"), who, marker)
  }

  func value(_ map: ConstanceMap) throws -> ConstanceFields {
    guard let stage = map.inbound[columnId] else { throw ConstanceProblem.mapping }
    let parts = metadata
    return try ConstanceFields(title: title, note: parts.note, stage: stage,
                               assignee: parts.assignee, plannedDate: plannedDate).checked()
  }
}

struct ConstanceFields: Equatable, Codable, Sendable {
  static let unassigned = "Не назначен"
  var title: String
  var note: String
  var stage: Stage
  var assignee: String
  var plannedDate: String?

  func checked() throws -> Self {
    guard !title.clean.isEmpty, title.count <= 4096, note.utf8.count <= 250_000, assignee.count <= 200,
          !assignee.contains(where: \.isNewline), !title.contains("\0"), !note.contains("\0"),
          !assignee.contains("\0") else { throw ConstanceProblem.invalid }
    if let plannedDate {
      guard plannedDate.wholeMatch(of: #/\d{4}-\d{2}-\d{2}/#) != nil,
            let day = TaskDeadline.date(plannedDate), Self.civil(day) == plannedDate else { throw ConstanceProblem.date }
    }
    return self
  }

  static func civil(_ day: Date) -> String {
    let c = TaskDeadline.calendar.dateComponents([.year, .month, .day], from: day)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }
  var localDate: String { plannedDate.flatMap { TaskDeadline.date($0) }.map(TaskDeadline.string) ?? TaskDeadline.none }

  /// Updating the fields and moving the card are separate MCP operations.
  /// Use the same comparison for the confirmation and the first write.
  enum Write { case create, move, edit, editAndMove }
  func write(to peer: Self?) -> Write {
    guard let peer else { return .create }
    guard stage != peer.stage else { return .edit }
    var moved = peer
    moved.stage = stage
    return self == moved ? .move : .editAndMove
  }

  func description(marker: UUID?) -> String {
    var tags = [String]()
    if assignee != Self.unassigned { tags.append("Исполнитель (Голос) · " + assignee) }
    if let marker { tags.append("[Голос · \(marker.uuidString.lowercased())]") }
    guard !tags.isEmpty else { return note }
    return (note.isEmpty ? "" : note + "\n\n") + tags.joined(separator: "\n")
  }

  func apply(to work: inout Work) {
    work.name = title
    work.note = note
    work.stage = stage
    work.who = assignee
    work.due = localDate
  }
}

extension Work {
  func constanceFields() throws -> ConstanceFields {
    let date = TaskDeadline.date(due).map(ConstanceFields.civil)
    guard date != nil || due.isEmpty || due == TaskDeadline.none else { throw ConstanceProblem.date }
    return try ConstanceFields(title: name, note: note, stage: stage,
                               assignee: who.isEmpty ? ConstanceFields.unassigned : who, plannedDate: date).checked()
  }
}

struct ConstanceBoard: Codable, Equatable, Sendable {
  let environment: ConstanceEnvironment
  var columns: [ConstanceColumn]
  var tasks: [ConstanceCard]
  func validate(_ id: UUID) throws {
    guard id == environment.id, !environment.name.clean.isEmpty, !columns.isEmpty,
          columns.count <= 100, tasks.count <= 10_000,
          Set(columns.map(\.id)).count == columns.count, Set(columns.map(\.position)).count == columns.count,
          Set(tasks.map(\.id)).count == tasks.count,
          columns.allSatisfy({ $0.environmentId == id && !$0.title.clean.isEmpty }),
          tasks.allSatisfy({ !$0.updatedAt.clean.isEmpty && $0.updatedAt.count <= 120 }) else {
      throw ConstanceProblem.invalid
    }
    let markers = tasks.compactMap { $0.metadata.marker }
    guard Set(markers).count == markers.count else { throw ConstanceProblem.duplicate }
    let suggested = ConstanceMap(columns)
    for task in tasks { _ = try task.value(suggested) }
  }
}

/// This boundary exposes only the six board operations used by Golos.
/// No arbitrary MCP action can be chosen by a model or a saved conversation.
@MainActor protocol ConstanceAPI {
  var endpoint: ConstanceEndpoint { get }
  func environments() async throws -> [ConstanceEnvironment]
  func board(_ id: UUID) async throws -> ConstanceBoard
  func create(_ value: ConstanceFields, column: UUID, marker: UUID) async throws -> ConstanceCard
  func edit(_ id: UUID, value: ConstanceFields, marker: UUID?) async throws -> ConstanceCard
  func move(_ id: UUID, column: UUID, position: Int) async throws
  func delete(_ id: UUID) async throws
}

struct ConstanceConfig: Sendable, Codable, Equatable {
  let project: UUID
  let endpoint: ConstanceEndpoint
  let environment: ConstanceEnvironment
  var mapping: ConstanceMap
  var credential: ConstanceCredential {
    .init(project: project, endpoint: endpoint, environment: environment.id)
  }
  var account: String { credential.account }
}

/// Only identity, never a credential value or an arbitrary Keychain account.
/// A retry can only target the Constance namespace of the selected profile.
struct ConstanceCredential: Sendable, Codable, Equatable {
  let project: UUID
  let endpoint: ConstanceEndpoint
  let environment: UUID
  var account: String {
    let identity = [project.uuidString, endpoint.url.absoluteString, environment.uuidString].joined(separator: "/")
    return "constance-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}
