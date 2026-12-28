import Foundation

nonisolated enum Speaker: String, Codable, Equatable, Sendable {
    case me
    case participants

    /// Подпись для отображения (RU).
    var displayName: String {
        switch self {
        case .me: return "я"
        case .participants: return "участники"
        }
    }
}

nonisolated struct TranscriptSegment: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    let speaker: Speaker
    let text: String
}

nonisolated struct Transcript: Codable, Equatable, Sendable {
    let meetingId: String
    let asrModel: String
    let segments: [TranscriptSegment]
}
