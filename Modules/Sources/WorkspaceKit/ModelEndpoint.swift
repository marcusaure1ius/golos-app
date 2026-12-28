import Foundation

/// Canonical OpenAI-compatible API root. Stored addresses must pass the same
/// validation on reload. The address is also the boundary for credentials.
public struct ModelEndpoint: Hashable, Sendable, Codable, Identifiable {
  public static let openRouter = ModelEndpoint(base: URL(string: "https://openrouter.ai/api/v1")!)
  static let openAI = ModelEndpoint(base: URL(string: "https://api.openai.com/v1")!)
  public let base: URL
  public var id: String { base.absoluteString }
  public var completions: URL { base.appendingPathComponent("chat/completions") }
  public var models: URL { base.appendingPathComponent("models") }
  public var displayName: String { self == .openRouter ? "OpenRouter" : id }
  public var loopback: Bool { Self.isLocal(base.host) }

  private init(base: URL) { self.base = base }
  private static func isLocal(_ host: String?) -> Bool {
    ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host?.lowercased() ?? "")
  }

  public init(_ address: String) throws {
    let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard raw.utf8.count <= 1024, !raw.contains("\\"),
          let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
          let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(), !host.isEmpty,
          scheme == "https" || (scheme == "http" && Self.isLocal(host)),
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          (1...65535).contains(parts.port ?? 443), !(parts.percentEncodedHost ?? "").contains("%"),
          !parts.percentEncodedPath.contains("%"), !parts.percentEncodedPath.contains("//"),
          !Self.resemblesKey(parts.path),
          !parts.percentEncodedPath.hasPrefix("/."), !parts.percentEncodedPath.contains("/./"),
          !parts.percentEncodedPath.contains("/.."), !raw.hasSuffix(":")
    else { throw ModelConnectionError.address }
    var canonical = parts
    canonical.scheme = scheme
    canonical.host = host
    if parts.port == (scheme == "https" ? 443 : 80) { canonical.port = nil }
    var path = parts.path
    if path.hasSuffix("/") { path.removeLast() }
    for suffix in ["/chat/completions", "/models"] where path.hasSuffix(suffix) {
      path.removeLast(suffix.count)
      break
    }
    canonical.path = path.isEmpty ? "/v1" : path
    guard let base = canonical.url,
          URLComponents(url: base, resolvingAgainstBaseURL: false)?.host?.lowercased() == host
    else { throw ModelConnectionError.address }
    self.base = base
  }

  public init(from decoder: Decoder) throws {
    try self.init(decoder.singleValueContainer().decode(String.self))
  }

  public func encode(to encoder: Encoder) throws {
    var field = encoder.singleValueContainer()
    try field.encode(id)
  }

  public static func validModel(_ id: String) -> Bool {
    (1...256).contains(id.utf8.count) && !resemblesKey(id) && !id.unicodeScalars.contains {
      CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
    }
  }

  private static func resemblesKey(_ value: String) -> Bool {
    value.range(of: #"(?:^|/)sk-[A-Za-z0-9_-]{16,}"#, options: .regularExpression) != nil
  }

  public func bearer(_ secret: String) throws -> String? {
    let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    if key.isEmpty && loopback { return nil }
    guard key.isEmpty || !(key.count >= 8 ? id.contains(key) : base.pathComponents.contains(key)) else {
      throw ModelConnectionError.address
    }
    guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
      throw ModelConnectionError.key
    }
    return "Bearer " + key
  }

  public func discover(key: String, session: URLSession? = nil) async throws -> [String] {
    try Task.checkCancellation()
    var req = URLRequest(url: models, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    req.httpShouldHandleCookies = false
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue(try bearer(key), forHTTPHeaderField: "Authorization")
    let connection = session ?? Self.session
    do {
      let (bytes, response) = try await connection.bytes(for: req, delegate: AgentRedirectGuard())
      defer { bytes.task.cancel() }
      guard let http = response as? HTTPURLResponse else { throw ModelConnectionError.invalid }
      guard http.statusCode == 200 else { throw ModelConnectionError.http(http.statusCode) }
      let limit = 8_388_608
      guard response.expectedContentLength <= limit else { throw ModelConnectionError.invalid }
      var data = Data()
      for try await byte in bytes {
        guard data.count < limit else { throw ModelConnectionError.invalid }
        data.append(byte)
      }
      try Task.checkCancellation()
      return try Self.decodeModels(data, excluding: key)
    } catch let error as ModelConnectionError { throw error }
    catch is CancellationError { throw CancellationError() }
    catch { try Task.checkCancellation(); throw ModelConnectionError.network }
  }

  static func decodeModels(_ data: Data, excluding key: String) throws -> [String] {
    struct Listing: Decodable {
      struct Row: Decodable { let id: String? }
      let data: [Row]
    }
    guard let listing = try? JSONDecoder().decode(Listing.self, from: data), listing.data.count <= 20_000 else {
      throw ModelConnectionError.invalid
    }
    let names = Set(listing.data.compactMap(\.id).filter {
      validModel($0) && (key.isEmpty || !$0.contains(key))
    })
    guard !names.isEmpty else { throw ModelConnectionError.empty }
    return names.sorted()
  }

  static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 45
    return URLSession(configuration: config)
  }()
}

public enum ModelConnectionError: LocalizedError, Equatable {
  case address, key, invalid, empty, network, http(Int)
  public var errorDescription: String? {
    switch self {
    case .address: "Укажи адрес API с HTTPS без параметров и ключа. На этом Mac допустим HTTP для localhost."
    case .key: "Проверь ключ API. Без ключа можно подключить сервер на этом Mac."
    case .invalid: "Не удалось прочитать список моделей. Проверь адрес API или укажи модель вручную."
    case .empty: "Сервер не вернул ни одной модели. Укажи идентификатор вручную."
    case .network: "Нет связи с сервером. Проверь адрес и подключение."
    case .http(401), .http(403): "Сервер отклонил запрос. Проверь ключ и доступ к моделям."
    case .http(404), .http(405): "Список моделей недоступен. Проверь адрес или укажи модель вручную."
    case .http(let status): "Не удалось получить список моделей (код \(status))."
    }
  }
}

/// A consent can never migrate to a different server, model or key revision.
public struct ModelRoute: Sendable, Equatable {
  public let endpoint: ModelEndpoint
  public let model: String
  public let revision: UUID?
  public var label: String { endpoint.displayName + " · " + model }

  public init(endpoint: ModelEndpoint = .openRouter, model: String, revision: UUID? = nil) {
    self.endpoint = endpoint
    self.model = model
    self.revision = revision
  }
}
