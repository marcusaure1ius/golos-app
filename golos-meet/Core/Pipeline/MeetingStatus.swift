import Foundation

nonisolated enum MeetingStatus: String, Codable, Equatable, Sendable {
    case recording
    case processing
    case summarizing
    case ready
    case failed
    case discarded
}
