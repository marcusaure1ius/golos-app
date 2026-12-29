import Foundation

extension Library {
  func enableInsights(_ enabled: Bool) {
    inboxSettings.suggestions = enabled
    for item in projects {
      item.insights = nil
      item.insightError = nil
      item.nextInsightScan = nil
    }
    if enabled { Task { await refreshInsights(force: true) } }
  }

  func snooze(_ id: InboxID, until date: Date) {
    guard date > inboxTime, inboxEntries.contains(where: { $0.id == id }), !inboxSettings.archived.contains(id) else { return }
    if inboxSettings.snoozed == nil { inboxSettings.snoozed = [:] }
    inboxSettings.snoozed?[id] = date
    inboxSettings.read.remove(id)
  }

  func decline(_ id: InboxID) {
    guard let entry = inboxEntries.first(where: { $0.id == id }), let row = entry.insight else { return }
    entry.owner?.automation.decide(row, approved: false)
    if inboxSettings.declined == nil { inboxSettings.declined = [] }
    inboxSettings.declined?.insert(id)
    inboxSettings.archived.insert(id)
    inboxSettings.read.insert(id)
  }

  func returnEntry(_ id: InboxID) {
    inboxSettings.archived.remove(id)
    inboxSettings.declined?.remove(id)
    inboxSettings.snoozed?[id] = nil
    inboxSettings.read.remove(id)
  }

  private func owner(of row: ProjectInsight, runID: UUID? = nil) throws -> Model {
    let id = InboxID.insight(project: row.project, key: row.id)
    guard (inboxSettings.suggestions != false || runID != nil), !busy, !blocked,
          !inboxSettings.archived.contains(id), inboxSettings.accepted?.contains(id) != true,
          (inboxSettings.snoozed?[id] ?? .distantPast) <= inboxTime,
          let owner = projects.first(where: { $0.uid == row.project }), let scan = owner.insights else { throw InsightProblem.stale }
    if let runID {
      guard let run = owner.automation.run(runID), run.project == row.project, run.state == .review,
            owner.automation.rule(run.kind)?.mode == .active, run.pending.contains(row.approvalID) else {
        throw InsightProblem.stale
      }
    }
    guard scan.matches(owner), scan.rows.contains(row), owner.canCite(row.links) else { throw InsightProblem.stale }
    return owner
  }

  func discussInsight(_ row: ProjectInsight) async throws {
    let project = try owner(of: row)
    let active = m, previous = project.insights?.memoryRevision
    let fresh = try await project.analyzeProject()
    try Task.checkCancellation()
    guard try owner(of: row) === project, active === m, fresh.memoryRevision == previous, fresh.rows.contains(row) else {
      project.insights = fresh
      throw InsightProblem.stale
    }
    let id = InboxID.insight(project: row.project, key: row.id)
    visit(project) {
      if let index = project.threads.firstIndex(where: { $0.alertID == id && project.notice(for: $0) == row.discussion }) {
        project.show(index)
        return
      }
      for (index, thread) in project.threads.enumerated() {
        if let sent = thread.messages.last(where: { $0.alertID == id && $0.notice == row.discussion }) {
          project.show(index)
          project.focusedAnswer = sent.id
          return
        }
      }
      project.newChat()
      for link in row.links { project.attach(link) }
      project.threads[project.current].alertText = row.discussion
      project.threads[project.current].alertID = id
      project.replyMode = .local
    }
    inboxSettings.read.insert(id)
  }

  @discardableResult func confirmInsight(_ row: ProjectInsight) async throws -> Int? {
    try await commitInsight(row, offer: nil)
  }

  @discardableResult func confirmInsight(_ offer: AutomationOffer, runID: UUID) async throws -> Int? {
    guard offer.run == runID else { throw InsightProblem.stale }
    return try await commitInsight(offer.row, offer: offer)
  }

  private func commitInsight(_ row: ProjectInsight, offer: AutomationOffer?) async throws -> Int? {
    let runID = offer?.run
    let project = try owner(of: row, runID: runID)
    let run = runID.flatMap { project.automation.run($0) }
    if let offer, !project.canReview(offer) { throw InsightProblem.stale }
    func current() -> Bool {
      guard let run else { return runID == nil && inboxSettings.suggestions != false }
      return project.automation.run(run.id) == run && project.automation.rule(run.kind)?.version == offer?.version
    }
    let expected = project.insights?.memoryRevision
    let access = project.insights?.accessRevision
    let fresh = try await project.analyzeProject(including: run?.meeting, while: current)
    try Task.checkCancellation()
    guard try owner(of: row, runID: runID) === project, current(), fresh.memoryRevision == expected,
          fresh.accessRevision == access, fresh.rows.contains(row) else {
      project.insights = fresh
      throw InsightProblem.stale
    }
    let id = InboxID.insight(project: row.project, key: row.id)
    let old = inboxSettings, cards = project.work, high = project.high, journal = project.automation
    var created: Int?
    if case let .missing(title, actor, due) = row.kind {
      let top = max(high, cards.map(\.id).max() ?? 0)
      let signature = AgentEdit.key(title)
      guard top < Int.max, !signature.isEmpty, !cards.contains(where: {
        AgentEdit.key($0.name) == signature || $0.agentSignature == signature
      }) else { throw InsightProblem.stale }
      project.high = top + 1
      project.work.append(Work(id: top + 1, name: title, who: actor, due: TaskDeadline.freeze(due),
                               note: row.evidence.map(\.fragment).joined(separator: "\n"), links: row.links,
                               origin: UUID(), agentSignature: signature, provenance: row.links, prefix: "T"))
      created = top + 1
    }
    if inboxSettings.accepted == nil { inboxSettings.accepted = [] }
    inboxSettings.accepted?.insert(id)
    inboxSettings.read.insert(id)
    project.automation.decide(row, approved: true, created: created)
    // Write the card and its receipt in the same compare-and-swap.
    guard persist() else {
      inboxSettings = old
      project.high = high
      project.work = cards
      project.automation = journal
      throw InsightProblem.storage
    }
    if created != nil { await project.refreshInsights(force: true) }
    return created
  }
}
