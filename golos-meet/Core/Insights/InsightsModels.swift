import Foundation

/// Один пункт действий из встречи.
struct ActionPoint: Equatable, Identifiable {
    let id: UUID                 // генерится в Swift при разборе ответа LLM; для SwiftUI
    let text: String
    var owner: String? = nil     // ответственный, если выделен (nil — норма)
    var done: Bool = false        // отмечен как выполненный в UI
}

// MARK: - Codable conformance with backward compatibility
extension ActionPoint: Codable {
    enum CodingKeys: String, CodingKey {
        case id, text, owner, done
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(owner, forKey: .owner)
        try container.encode(done, forKey: .done)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        owner = try container.decodeIfPresent(String.self, forKey: .owner)
        done = try container.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }
}

/// Результат LLM-постобработки одной встречи. Ложится рядом с transcript.json.
struct MeetingInsights: Codable, Equatable {
    static let currentSchemaVersion = 1

    let meetingId: String
    let llmModel: String
    let generatedAt: Date
    let title: String
    let summary: String
    let actionPoints: [ActionPoint]
    var schemaVersion: Int? = nil

    static func encoded(_ insights: MeetingInsights) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(insights)
    }

    static func decoded(_ data: Data) throws -> MeetingInsights {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(MeetingInsights.self, from: data)
    }

    /// A task in the workspace references an action point by UUID. Reuse that
    /// ID and the user's checkmark only on an unambiguous match in this meeting.
    /// Read at commit time so a click during generation is not lost.
    func writeRegenerated(to url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            try write(to: url)
            return
        }
        let previous = try Self.decoded(Data(contentsOf: url))
        guard previous.meetingId == meetingId else { throw CocoaError(.fileReadCorruptFile) }
        struct Key: Hashable {
            let text: String
            let person: String
            init(_ point: ActionPoint) {
                text = point.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                person = (point.owner ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        let old = Dictionary(grouping: previous.actionPoints, by: { Key($0) })
        let new = Dictionary(grouping: actionPoints, by: { Key($0) })
        let ids = Dictionary(grouping: previous.actionPoints, by: \.id)
        let linked = actionPoints.map { point in
            let key = Key(point)
            guard !key.text.isEmpty, new[key]?.count == 1, old[key]?.count == 1,
                  let original = old[key]?.first, ids[original.id]?.count == 1 else { return point }
            return ActionPoint(id: original.id, text: point.text, owner: point.owner, done: original.done)
        }
        try Self(meetingId: meetingId, llmModel: llmModel, generatedAt: generatedAt,
                 title: title, summary: summary, actionPoints: linked, schemaVersion: schemaVersion).write(to: url)
    }

    func write(to url: URL) throws { try Self.encoded(self).write(to: url, options: .atomic) }
}
