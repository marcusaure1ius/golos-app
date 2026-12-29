import Foundation

/// Ephemeral index for *one* transcript during one result set. The exact
/// source time can differ from the integer displayed by the timecode.
struct TranscriptMatches {
  private let lines: [WorkspaceLine]
  private let bySecond: [Double: [Int]]?
  private static let tolerance = 0.0001

  init(lines: [WorkspaceLine], indexed: Bool) {
    self.lines = lines
    guard indexed else { bySecond = nil; return }
    var buckets = [Double: [Int]]()
    for (i, line) in lines.enumerated() {
      if Task.isCancelled { break }
      if let time = line.offset { buckets[time.rounded(.down), default: []].append(i) }
    }
    bySecond = buckets
  }

  func link(_ match: WorkspaceMatch, in recording: WorkspaceRecording, revision: String?) -> Attachment? {
    if let revision, let indexed = match.transcriptRevision, indexed != revision { return nil }
    guard case let .recording(id, start) = match.source, id == recording.id else { return nil }
    let quote = match.passage.text.clean
    guard !quote.isEmpty else { return nil }
    let candidates: [WorkspaceLine]
    if let start {
      guard start.isFinite, start >= 0 else { return nil }
      func atTime(_ line: WorkspaceLine) -> Bool {
        guard let time = line.offset else { return false }
        return abs(time - start) < Self.tolerance
      }
      if let bySecond {
        // Include both sides of an integer boundary, then recheck the
        // unrounded timestamp. Never rely on the first line at a timecode.
        let keys = Set([(start - Self.tolerance).rounded(.down), (start + Self.tolerance).rounded(.down)])
        candidates = keys.flatMap { bySecond[$0] ?? [] }.map { lines[$0] }.filter(atTime)
      } else { candidates = lines.filter(atTime) }
    } else { candidates = lines }
    let full = candidates.filter { $0.text.clean == quote }
    let fits = full.isEmpty ? candidates.filter { $0.text.clean.contains(quote) } : full
    guard fits.count == 1, let line = fits.first else { return nil }
    var link = Attachment(recording, line: line, revision: revision)
    if quote != line.text.clean {
      guard let range = TranscriptRange(match.passage.id, excerpt: quote, line: line.text) else { return nil }
      link.recordingFragment = match.passage.id
      link.recordingRange = range
    }
    return link
  }
}

/// Store positions and checksums only. Both the parent and the excerpt must
/// still match when the answer, including any local follow-up, is computed.
struct TranscriptRange: Codable, Hashable, Sendable {
  let fragment: String
  let offset: Int
  let length: Int
  let digest: String

  init?(_ fragment: String, excerpt: String, line: String) {
    let body = Data(line.clean.utf8), quote = Data(excerpt.utf8)
    guard !fragment.isEmpty, !quote.isEmpty, let range = body.range(of: quote) else { return nil }
    self.fragment = fragment
    offset = range.lowerBound
    length = range.count
    digest = WorkspaceMemory.lineDigest(excerpt)
  }

  func read(_ id: String, from line: String) throws -> String {
    let body = Data(line.clean.utf8)
    guard id == fragment, offset >= 0, length > 0, length <= body.count, offset <= body.count - length,
          let text = String(data: body[offset..<(offset + length)], encoding: .utf8),
          WorkspaceMemory.lineDigest(text) == digest else { throw LocalReadError.sourceUnavailable }
    return text
  }
}

struct ReadTranscript: Sendable {
  let lines: [WorkspaceLine]
  let revision: String?
  static let unavailable = Self(lines: [], revision: nil)

  /// All local readers share the same boundary. Never fall back to an entire
  /// line for legacy pins whose subrange cannot be verified on this device.
  func scoped(to pin: Attachment, in recording: WorkspaceRecording) throws -> some Collection<AgentLine> {
    guard pin.recordingID == recording.id, pin.transcriptRevision == nil || pin.transcriptRevision == revision
    else { throw LocalReadError.sourceUnavailable }
    var selected = lines
    if pin.hasPassage {
      selected = try lines.filter { line in
        try Task.checkCancellation()
        if let key = pin.segmentKey, line.key != key { return false }
        if pin.segmentKey == nil, let stamp = pin.stamp, line.time != stamp { return false }
        if let digest = pin.recordingDigest, WorkspaceMemory.lineDigest(line.text) != digest { return false }
        return true
      }
      guard selected.count == 1 else { throw LocalReadError.sourceUnavailable }
    }
    let excerpt: String?
    if let id = pin.recordingFragment {
      guard let range = pin.recordingRange, pin.recordingDigest != nil,
            let line = selected.first else { throw LocalReadError.sourceUnavailable }
      excerpt = try range.read(id, from: line.text)
    } else {
      guard pin.recordingRange == nil else { throw LocalReadError.sourceUnavailable }
      excerpt = nil
    }
    return selected.lazy.map { line in
      var link = Attachment(recording, line: line, revision: revision)
      link.recordingFragment = pin.recordingFragment
      link.recordingRange = pin.recordingRange
      return AgentLine(text: excerpt ?? line.text, date: recording.date, source: link, speaker: line.speaker)
    }
  }
}

extension Model {
  func readTranscript(_ recording: WorkspaceRecording) async throws -> ReadTranscript {
    try Task.checkCancellation()
    let project = uid
    guard recordings.contains(recording) else { return .unavailable }
    let revision = recordingSource.revision?(project, recording.id)
    guard recordingSource.revision == nil || revision != nil else { return .unavailable }
    let lines = try await recordingSource.loadTranscript(project, recording.id)
    try Task.checkCancellation()
    guard project == uid, recordings.contains(recording),
          revision == recordingSource.revision?(project, recording.id) else { return .unavailable }
    return ReadTranscript(lines: lines, revision: revision)
  }

  /// Keep the search engine's ordering, including gaps for stale entries.
  /// Never retain content across searches or share it across owners.
  func resolvedMatches(_ entries: [WorkspaceMatch], within scope: Set<UUID>) async throws -> [Attachment?] {
    struct Origin: Hashable {
      let project: UUID
      let recording: String
    }
    try Task.checkCancellation()
    let requester = uid
    var groups = [Origin: [Int]]()
    var order = [Origin]()
    for (index, match) in entries.enumerated() {
      let project = match.ownerID ?? requester
      guard scope.contains(project), case let .recording(key, _) = match.source else { continue }
      let origin = Origin(project: project, recording: key)
      if groups[origin] == nil { order.append(origin) }
      groups[origin, default: []].append(index)
    }
    var resolved = [Attachment?](repeating: nil, count: entries.count)
    var checked = [(Origin, Model, WorkspaceRecording, String?)]()
    for origin in order {
      try Task.checkCancellation()
      guard uid == requester, let model = owner(origin.project), let indices = groups[origin],
            let record = model.recordings.first(where: { $0.id == origin.recording }) else { continue }
      let snapshot = try await model.readTranscript(record)
      guard !snapshot.lines.isEmpty else { continue }
      let scan = Task.detached(priority: .userInitiated) {
        let table = TranscriptMatches(lines: snapshot.lines, indexed: indices.count > 1)
        return try indices.map { index in
          try Task.checkCancellation()
          return table.link(entries[index], in: record, revision: snapshot.revision)
        }
      }
      let links = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
      checked.append((origin, model, record, snapshot.revision))
      for (i, link) in zip(indices, links) { resolved[i] = link }
    }
    try Task.checkCancellation()
    guard uid == requester else { throw CancellationError() }
    // All membership, version and title checks below share a single
    // main-actor turn, after the final asynchronous read has completed.
    for (origin, model, record, revision) in checked {
      let valid = owner(origin.project) === model && model.recordings.contains(record) &&
        model.recordingSource.revision?(origin.project, origin.recording) == revision
      for i in groups[origin] ?? [] {
        resolved[i] = valid ? resolved[i].map { routed($0, in: model) } : nil
      }
    }
    for (i, match) in entries.enumerated() where scope.contains(match.ownerID ?? requester) {
      if case .document = match.source { resolved[i] = resolve(match) }
    }
    return resolved
  }
}
