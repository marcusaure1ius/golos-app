import Foundation

extension InsightScan.Inputs {
  var selectedMeetings: [(Date, Attachment)] {
    let all = manual.map { ($0.date, Attachment($0)) } + remote.map { ($0.date, Attachment($0)) }
    let ordered = all.sorted { $0.0 == $1.0 ? $0.1.meetingToken < $1.1.meetingToken : $0.0 > $1.0 }
    var recent = Array(ordered.prefix(12))
    if let event, !recent.contains(where: { $0.1.meetingToken == event }),
       let source = ordered.first(where: { $0.1.meetingToken == event }) {
      recent[recent.count - 1] = source
    }
    return recent
  }

  // A durable digest only. Re-validate the inputs to an already completed
  // comparison without invoking that step or persisting its source text.
  func digest(access: String?, memory: String?) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    var values = [uid.uuidString, name, String(linked), String(available), access ?? "", memory ?? "",
                  try encoder.encode(cards).base64EncodedString(), try encoder.encode(documents).base64EncodedString()]
    for (_, link) in selectedMeetings {
      values.append(link.meetingToken)
      if let entry = manual.first(where: { $0.id == link.meetingID }) {
        values.append(ProjectInsight.hash([entry.name, entry.text, String(entry.date.timeIntervalSinceReferenceDate)]))
      } else if let entry = remote.first(where: { $0.id == link.recordingID }) {
        values += [entry.name, String(entry.date.timeIntervalSinceReferenceDate)]
      }
    }
    for doc in local.prefix(20) { values += [doc.url.absoluteString, doc.revision?.uuidString ?? ""] }
    return ProjectInsight.hash(values + revisions.map { $0 ?? "" })
  }
}

extension Model {
  /// Local-only policies do allow a local read. The host must still confirm
  /// project membership and the current ownership/version of each source.
  func analysisRevision(_ inputs: InsightScan.Inputs) async throws -> String? {
    guard allowsAnalysis, uid == inputs.uid, linked == inputs.linked else { throw InsightProblem.denied }
    guard linked, let service = knowledge?.agent else { return nil }
    var sources = Set(inputs.documents.prefix(20).map { WorkspaceGeneration.Source.document($0) })
    for (_, link) in inputs.selectedMeetings {
      if let source = link.agentSource { sources.insert(source) }
    }
    do {
      let access = try await service.authorize(uid, sources)
      guard access.owners.contains(where: { $0.id == uid }) else { throw InsightProblem.denied }
      return access.revision
    } catch is CancellationError { throw CancellationError() }
    catch {
      insights = nil
      throw InsightProblem.denied
    }
  }

  func validateAutomationInputs(_ run: AutomationRun) async throws {
    let inputs = InsightScan.Inputs(self, event: run.meeting)
    let memory = linked ? knowledge?.memory : nil
    let revision: String?
    if let current = memory?.currentRevision { revision = try await current() }
    else { revision = try await memory?.read(uid).revision }
    let permission = try await analysisRevision(inputs)
    try Task.checkCancellation()
    for doc in docs.prefix(20) {
      if let stamp = doc.fileStamp, (try? WorkspaceFile.revision(at: doc.url)) != stamp { throw InsightProblem.stale }
    }
    guard inputs == InsightScan.Inputs(self, event: run.meeting),
          try inputs.digest(access: permission, memory: revision) == run.inputDigest else { throw InsightProblem.stale }
  }
}
