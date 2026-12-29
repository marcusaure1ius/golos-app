import Foundation

enum InsightProblem: Error, LocalizedError, Equatable {
  case stale, denied, missingMeeting, unreadable, full, storage, busy
  var errorDescription: String? {
    switch self {
    case .stale: "Данные изменились. Обнови предложения и проверь их ещё раз."
    case .denied: "Нет доступа к проекту или источнику. Проверь подключение."
    case .missingMeeting: "Этой встречи больше нет в проекте. Верни встречу в проект или пропусти оставшиеся предложения."
    case .unreadable: "Не удалось прочитать материалы. Проверь доступ к файлам и расшифровкам."
    case .full: "Проект слишком велик для полной проверки."
    case .storage: "Не удалось сохранить результат. Проверь доступ к хранилищу."
    case .busy: "Идёт другая проверка проекта. Повтори чуть позже."
    }
  }
}

/// An in-memory snapshot. Local state is captured before crossing any async
/// boundary. A commit re-reads sources, including the host's permission fence.
struct InsightScan: Sendable {
  struct Inputs: Equatable, Sendable {
    struct Local: Equatable, Sendable {
      let url: URL
      let revision: UUID?
    }
    let uid: UUID
    let name: String
    let linked: Bool
    let membership: UUID?
    let cards: [Work]
    let manual: [Minutes]
    let remote: [WorkspaceRecording]
    let revisions: [String?]
    let event: String?
    let documents: [WorkspaceDocument]
    let local: [Local]
    let available: Bool

    @MainActor init(_ model: Model, event: String? = nil) {
      self.event = event
      uid = model.uid
      name = model.name
      linked = model.linked
      membership = model.host?.membershipRevision
      cards = model.work
      manual = model.meetings
      documents = model.availableDocuments
      local = model.docs.map { .init(url: $0.url, revision: $0.revision) }
      remote = model.recordings
      revisions = remote.filter { Attachment($0).meetingToken == event }.prefix(1).map {
        model.recordingSource.revision?(model.uid, $0.id)
      } + remote.prefix(12).map { model.recordingSource.revision?(model.uid, $0.id) }
      if case .scanned(let unavailable) = model.recordingSource.availability(model.uid) {
        available = unavailable == nil
      } else { available = false }
    }
  }

  let inputs: Inputs
  let rows: [ProjectInsight]
  let limited: Bool
  let memoryRevision: String?
  let checkedAt: Date
  let readMeetings: Set<String>
  let accessRevision: String?

  @MainActor func matches(_ m: Model) -> Bool {
    m.allowsAnalysis && inputs == Inputs(m, event: inputs.event)
  }
}

extension Model {
  var allowsAnalysis: Bool {
    guard !demo, !wasLinked || linked else { return false }
    guard let host else { return true }
    return !host.blocked && host.pendingDeletion == nil && host.projects.contains { $0 === self }
  }

  /// Bounded, local read only. No planner, generation, external service,
  /// assignment or indexing request is made along this path.
  func analyzeProject(at now: Date = .now, including event: String? = nil,
                      while active: () -> Bool = { true }) async throws -> InsightScan {
    func checkActivity() throws {
      try Task.checkCancellation()
      guard active() else { throw InsightProblem.stale }
      guard allowsAnalysis else { throw InsightProblem.denied }
    }
    try checkActivity()
    let inputs = InsightScan.Inputs(self, event: event)
    try checkActivity()
    let permission = try await analysisRevision(inputs)
    func check() throws {
      try checkActivity()
      guard inputs == InsightScan.Inputs(self, event: event) else { throw InsightProblem.stale }
    }
    try check()
    let memory = linked ? knowledge?.memory : nil
    let snapshot = try await memory?.read(uid)
    try check()
    let withdrawn = snapshot?.withdrawn ?? []
    let skipLibrary = snapshot?.limited == true || snapshot?.omitted == true
    var comparison = InsightComparison(project: uid, tasks: work)
    comparison.partial = skipLibrary || !inputs.available
    if !inputs.available || (skipLibrary && !inputs.remote.isEmpty) { comparison.truncatedMeetings = true }
    for claim in snapshot?.current ?? [] where [.decision, .agreement].contains(claim.kind) && claim.qualifications.isEmpty {
      guard let link = verifiedLinks(for: claim)?.first else { continue }
      comparison.facts.append(.init(fragment: claim.text, source: link))
    }
    for pair in snapshot?.conflicts ?? [] {
      guard let a = verifiedLinks(for: pair.first)?.first, let b = verifiedLinks(for: pair.second)?.first else { continue }
      comparison.conflicts.append([.init(fragment: pair.first.text, source: a), .init(fragment: pair.second.text, source: b)])
    }
    let recent = inputs.selectedMeetings
    if inputs.manual.count + inputs.remote.count > recent.count { comparison.partial = true }
    // An older target still gets a report. Never create a proposal if a
    // later cancellation could have fallen in a gap in the reading window.
    if let event, !inputs.meetingEvents.suffix(12).contains(event) { comparison.truncatedMeetings = true }
    var readMeetings = Set<String>()
    for (_, source) in recent {
      try checkActivity()
      let batch: [AgentLine]
      if let id = source.meetingID, let entry = inputs.manual.first(where: { $0.id == id }) {
        guard entry.text.utf8.count <= 2_000_000 else { comparison.truncatedMeetings = true; continue }
        batch = await Task.detached(priority: .utility) { AgentLine.manual(entry) }.value
      } else if !skipLibrary, let record = inputs.remote.first(where: { $0.id == source.recordingID }) {
        let read = try await readTranscript(record)
        guard !read.lines.isEmpty else { comparison.truncatedMeetings = true; continue }
        if read.lines.count > 3_000 { comparison.truncatedMeetings = true; continue }
        batch = read.lines.compactMap { row in
          let ref = Attachment(record, line: row, revision: read.revision)
          if withdrawn.contains(where: { $0.covers(ref) }) { return nil }
          return AgentLine(text: row.text, date: record.date, source: ref, speaker: row.speaker)
        }
      } else { continue }
      guard batch.count <= 3_000, comparison.lines.count + batch.count <= 9_000 else {
        comparison.truncatedMeetings = true
        break
      }
      if !batch.isEmpty { readMeetings.insert(source.meetingToken) }
      comparison.lines += batch
    }

    let local = docs
    if !comparison.lines.isEmpty || !comparison.facts.isEmpty {
      if local.count > 20 || inputs.documents.count > 20 { comparison.partial = true }
      for doc in local.prefix(20) {
        try checkActivity()
        guard doc.revision != nil, doc.text.utf8.count <= 2_000_000 else { comparison.partial = true; continue }
        if let stamp = doc.fileStamp, (try? WorkspaceFile.revision(at: doc.url)) != stamp {
          comparison.partial = true
          continue
        }
        let fragments = await Task.detached(priority: .utility) { LocalAnswerEngine.paragraphs(doc.text) }.value
        if fragments.count > 300 { comparison.partial = true }
        for (i, text) in fragments.prefix(300).enumerated() {
          var ref = Attachment(doc)
          ref.segmentKey = "text#\(i)"
          comparison.materials.append(.init(fragment: text, source: ref))
        }
      }
      if !skipLibrary && linked, let read = knowledge?.read {
        for doc in inputs.documents.prefix(20) {
          try checkActivity()
          let chunks: [WorkspacePassage]
          do { chunks = try await read(uid, doc) }
          catch is CancellationError { throw CancellationError() }
          catch { comparison.partial = true; continue }
          if chunks.count > 300 { comparison.partial = true }
          for chunk in chunks.prefix(300) {
            let ref = Attachment(doc, passage: chunk)
            guard !withdrawn.contains(where: { $0.covers(ref) }) else { continue }
            for text in chunk.text.split(whereSeparator: \.isNewline).prefix(15) {
              comparison.materials.append(.init(fragment: String(text), source: ref))
              if comparison.materials.count >= 12_000 { break }
            }
            if comparison.materials.count >= 12_000 { break }
          }
          if comparison.materials.count >= 12_000 { comparison.partial = true; break }
        }
      }
    }
    try checkActivity()
    let job = Task.detached(priority: .utility) { [comparison] in try comparison.compare() }
    let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    try checkActivity()
    if let revision = snapshot?.revision, let read = memory?.currentRevision,
       try await read() != revision { throw InsightProblem.stale }
    try checkActivity()
    guard try await analysisRevision(inputs) == permission else { throw InsightProblem.stale }
    try check()
    guard result.rows.allSatisfy({ canCite($0.links) }) else { throw InsightProblem.stale }
    return .init(inputs: inputs, rows: result.rows, limited: result.limited, memoryRevision: snapshot?.revision, checkedAt: now, readMeetings: readMeetings, accessRevision: permission)
  }

  func refreshInsights(at now: Date = .now, force: Bool = false) async {
    guard !scanningInsights, allowsAnalysis, host?.inboxSettings.suggestions != false else { return }
    if !force, let nextInsightScan, nextInsightScan > now, insights?.matches(self) != false {
      // A manual correction can change (or revoke) memory without changing
      // the task list or source files. On inbox entry, do not wait five
      // minutes for a rescan. Reuse the analysis only at the same revision.
      guard host?.m.inbox == true, linked, let snapshot = insights,
            let read = knowledge?.memory?.currentRevision else { return }
      let stamp = try? await read()
      guard !scanningInsights, allowsAnalysis, !Task.isCancelled,
            host?.inboxSettings.suggestions != false,
            insights?.checkedAt == snapshot.checkedAt else { return }
      if let stamp, stamp == snapshot.memoryRevision, snapshot.matches(self) { return }
      insights = nil
    }
    scanningInsights = true
    defer { scanningInsights = false }
    nextInsightScan = now.addingTimeInterval(300)
    do {
      let found = try await analyzeProject(at: now) { self.host?.inboxSettings.suggestions != false }
      guard host?.inboxSettings.suggestions != false else { return }
      insights = found
      insightError = nil
    } catch is CancellationError {
      nextInsightScan = nil
      return
    }
    catch {
      insights = nil
      insightError = error as? InsightProblem ?? .unreadable
      nextInsightScan = now.addingTimeInterval(30)
    }
  }
}

extension Library {
  func refreshInsights(at now: Date = .now, force: Bool = false) async {
    guard !busy, !blocked else { return }
    if inboxTime < now || force { inboxTime = now }
    guard inboxSettings.suggestions != false else { return }
    for project in projects where !project.demo {
      guard !Task.isCancelled else { return }
      await project.refreshInsights(at: now, force: force)
    }
  }
}
