import Foundation

extension InsightScan.Inputs {
  var meetingEvents: [String] {
    let dates = manual.map { ($0.date, Attachment($0).meetingToken) } + remote.map { ($0.date, Attachment($0).meetingToken) }
    return dates.sorted { $0.0 == $1.0 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.1)
  }
}

extension Model {
  @discardableResult private func updateBook<T>(_ edit: (inout AutomationBook) throws -> T) throws -> T {
    let previous = automation
    var next = previous
    let result = try edit(&next)
    if previous == next { return result }
    next.trim()
    automation = next
    guard host?.persist() != false else {
      automation = previous
      automationError = .storage
      throw InsightProblem.storage
    }
    automationError = nil
    return result
  }

  func hiddenFromAutomation(_ key: String) -> Bool {
    guard let host else { return false }
    let settings = host.inboxSettings
    let id = InboxID.insight(project: uid, key: key)
    return settings.accepted?.contains(id) == true || settings.declined?.contains(id) == true ||
      settings.archived.contains(id) || (settings.snoozed?[id] ?? .distantPast) > host.inboxTime
  }

  private func report(_ scan: InsightScan, event: String?) -> AutomationReport {
    var result = AutomationReport(scan, for: event)
    result.omit(hiddenFromAutomation)
    return result
  }

  func previewAutomation(_ kind: AutomationKind, hour: Int = 9, now: Date = .now) async throws -> AutomationPreview {
    guard (0..<24).contains(hour), allowsAnalysis else { throw InsightProblem.denied }
    let revision = automationRevision
    let rule = automation.rule(kind)
    let scan = try await analyzeProject(at: now) { self.automationRevision == revision }
    guard automationRevision == revision else { throw InsightProblem.stale }
    let event = kind == .meeting ? scan.inputs.meetingEvents.last : nil
    return .init(revision: revision, kind: kind, hour: hour, scan: scan, event: event, report: report(scan, event: event), rule: rule)
  }

  func enableAutomation(_ preview: AutomationPreview, at date: Date = .now) async throws {
    guard preview.revision == automationRevision, preview.scan.matches(self), automation.rule(preview.kind) == preview.rule,
          preview.rule == nil, (0..<24).contains(preview.hour) else { throw InsightProblem.stale }
    let fresh = try await previewAutomation(preview.kind, hour: preview.hour, now: date)
    guard fresh.revision == preview.revision, fresh.rule == nil, fresh.report == preview.report, fresh.event == preview.event,
          fresh.scan.accessRevision == preview.scan.accessRevision,
          fresh.scan.memoryRevision == preview.scan.memoryRevision, preview.scan.matches(self) else { throw InsightProblem.stale }
    // Existing meetings were used for the preview only. Enabling cannot dump
    // the entire archive into the user's inbox.
    var rule = AutomationRule(kind: preview.kind, hour: preview.hour, start: date)
    if preview.kind == .meeting {
      if case .loading = recordingSource.availability(uid) { throw InsightProblem.unreadable }
      rule.seen.formUnion(fresh.scan.inputs.meetingEvents)
    }
    rule.seen.formUnion(automation.runs.filter { $0.kind == preview.kind }.map(\.event))
    try updateBook { book in
      guard automationRevision == preview.revision, book.rule(preview.kind) == nil else { throw InsightProblem.stale }
      book.rules.append(rule)
    }
  }

  func setAutomation(_ kind: AutomationKind, mode: AutomationRule.Mode?) throws {
    try updateBook { book in
      guard let i = book.rules.firstIndex(where: { $0.kind == kind }) else { throw InsightProblem.stale }
      if let mode {
        if mode == .active && !allowsAnalysis { throw InsightProblem.denied }
        book.rules[i].mode = mode
        book.rules[i].version = UUID()
      } else {
        book.rules.remove(at: i)
        for j in book.runs.indices where book.runs[j].kind == kind && !book.runs[j].terminal {
          book.runs[j].stop(.disabled)
        }
      }
    }
  }

  func cancelRun(_ id: UUID) throws {
    try updateBook { book in
      guard let i = book.runs.firstIndex(where: { $0.id == id && !$0.terminal }) else { throw InsightProblem.stale }
      book.runs[i].stop(.cancelled)
    }
  }

  func retryRun(_ id: UUID) throws {
    guard allowsAnalysis else { throw InsightProblem.denied }
    try updateBook { book in
      guard let i = book.runs.firstIndex(where: { $0.id == id && $0.state == .stopped }),
            book.rule(book.runs[i].kind)?.mode == .active else { throw InsightProblem.stale }
      if book.runs[i].reason == .changed || book.runs[i].report?.needsComparison == true {
        // Explicitly start a fresh comparison after invalidation. A retry
        // of an unchanged delivery must never run the comparison twice.
        book.runs[i].completed.removeAll { $0 == .compare }
        book.runs[i].report = nil
        book.runs[i].inputDigest = nil
      }
      book.runs[i].reason = nil
      book.runs[i].state = .running
    }
  }

  func finishReview(_ id: UUID) throws {
    try updateBook { book in
      guard let i = book.runs.firstIndex(where: { $0.id == id && $0.state == .review }) else { throw InsightProblem.stale }
      let pending = book.runs[i].pending
      book.runs[i].receipts += pending.map { .init(choice: $0, created: nil, approved: false, date: .now) }
      book.runs[i].state = .done
    }
  }

  private func enqueue(_ kind: AutomationKind, event: String, now: Date, manual: Bool = false) throws {
    try updateBook { book in
      guard let i = book.rules.firstIndex(where: { $0.kind == kind && $0.mode == .active }),
            !book.runs.contains(where: { $0.kind == kind && $0.event == event }),
            manual || !book.rules[i].seen.contains(event) else { return }
      book.rules[i].seen.insert(event)
      let run = AutomationRun(project: uid, kind: kind, event: event, started: now)
      book.runs.insert(run, at: 0)
    }
  }

  private func scheduleAutomation(at date: Date, calendar: Calendar) throws {
    for rule in automation.rules where rule.mode == .active && date >= rule.start {
      switch rule.kind {
      case .meeting:
        let events = InsightScan.Inputs(self).meetingEvents
        for token in events.filter({ !rule.seen.contains($0) }).prefix(12) {
          try enqueue(.meeting, event: token, now: date)
        }
      case .daily:
        if let event = rule.scheduled(date, calendar: calendar) {
          try enqueue(.daily, event: event, now: date)
        }
      }
    }
  }

  /// A replay uses the same key for the same meeting. Manual status reports
  /// are explicit runs and do not consume this afternoon's scheduled review.
  func runAutomationNow(_ kind: AutomationKind, now: Date = .now) async throws {
    guard allowsAnalysis, automation.rule(kind)?.mode == .active, !runningAutomation else { throw InsightProblem.busy }
    let event: String
    if kind == .meeting {
      guard let token = InsightScan.Inputs(self).meetingEvents.last else { throw InsightProblem.unreadable }
      event = token
      if let existing = automation.runs.first(where: { $0.kind == kind && $0.event == event }) {
        selectedRun = existing.id
        if existing.state == .stopped {
          try retryRun(existing.id)
          await processAutomations(at: now)
        }
        return
      }
    } else { event = ProjectInsight.hash(["manual", UUID().uuidString]) }
    try enqueue(kind, event: event, now: now, manual: true)
    selectedRun = automation.runs.first?.id
    await processAutomations(at: now)
  }

  /// Each transition is a durable checkpoint. Delivery is just an inbox
  /// projection of the committed run. No second side effect or remote write.
  func processAutomations(at now: Date = .now, calendar: Calendar = .current,
                          willPerform: @MainActor (UUID, AutomationRun.Step) async throws -> Void = { _,_ in }) async {
    guard !runningAutomation, !automation.rules.isEmpty, host?.busy != true, host?.blocked != true else { return }
    runningAutomation = true
    defer { runningAutomation = false }
    do {
      if allowsAnalysis { try scheduleAutomation(at: now, calendar: calendar) }
      let pending = automation.runs.reversed().filter { $0.state == .running }
      for run in pending {
        guard !Task.isCancelled else { return }
        guard let rule = automation.rule(run.kind), rule.mode == .active else { continue }
        let token = rule.version
        func active() -> Bool {
          automation.run(run.id)?.state == .running && automation.rule(run.kind)?.version == token
        }
        func verify() throws {
          try Task.checkCancellation()
          guard active() else { throw CancellationError() }
          guard allowsAnalysis, run.project == uid else { throw InsightProblem.denied }
          if let meeting = run.meeting, !InsightScan.Inputs(self).meetingEvents.contains(meeting) {
            throw InsightProblem.denied
          }
        }
        do {
          while let current = automation.run(run.id), let step = current.next, active() {
            try verify()
            try await willPerform(run.id, step)
            try verify()
            var next = current
            switch step {
            case .inspect:
              _ = try await analysisRevision(.init(self, event: run.meeting))
            case .compare:
              let scan = try await analyzeProject(at: now, including: run.meeting, while: active)
              if let event = run.meeting {
                guard scan.inputs.available, scan.readMeetings.contains(event) else { throw InsightProblem.unreadable }
              }
              next.report = report(scan, event: run.meeting)
              next.inputDigest = try scan.inputs.digest(access: scan.accessRevision, memory: scan.memoryRevision)
            case .deliver:
              try await validateAutomationInputs(current)
              guard var report = current.report, !report.needsComparison else { throw InsightProblem.stale }
              report.omit(hiddenFromAutomation)
              next.report = report
              next.state = report.choices.isEmpty ? .done : .review
            }
            try verify()
            next.completed.append(step)
            try updateBook { book in
              guard let index = book.runs.firstIndex(of: current) else { throw InsightProblem.stale }
              book.runs[index] = next
            }
          }
        } catch {
          guard active() else { continue }
          let reason: AutomationRun.Reason
          switch error {
          case InsightProblem.stale: reason = .changed
          case InsightProblem.denied: reason = .access
          case InsightProblem.storage: reason = .storage
          case is CancellationError: reason = .interrupted
          default: reason = .sources
          }
          try updateBook { book in
            guard let index = book.runs.firstIndex(where: { $0.id == run.id }) else { return }
            book.runs[index].stop(reason)
          }
        }
      }
    } catch { automationError = error as? InsightProblem ?? .storage }
  }

  func canReview(_ offer: AutomationOffer) -> Bool {
    guard let run = automation.run(offer.run), run.project == uid, run.state == .review,
          let rule = automation.rule(run.kind), rule.mode == .active, rule.version == offer.version,
          run.pending.contains(offer.row.approvalID), !hiddenFromAutomation(offer.id),
          let scan = insights, scan.memoryRevision == offer.memory, scan.accessRevision == offer.access,
          scan.rows.contains(offer.row), scan.matches(self), canCite(offer.row.links) else { return false }
    return true
  }

  func reviewRun(_ id: UUID) async throws -> [AutomationOffer] {
    guard let run = automation.run(id), run.project == uid, run.state == .review,
          let rule = automation.rule(run.kind), rule.mode == .active else { throw InsightProblem.stale }
    func current() -> Bool {
      automation.run(id) == run && automation.rule(run.kind)?.version == rule.version
    }
    let latest = try await analyzeProject(including: run.meeting, while: current)
    guard current() else { throw InsightProblem.stale }
    if let meeting = run.meeting, !latest.readMeetings.contains(meeting) {
      if latest.inputs.available && !latest.inputs.meetingEvents.contains(meeting) { throw InsightProblem.missingMeeting }
      throw InsightProblem.unreadable
    }
    insights = latest
    return latest.rows.filter { run.pending.contains($0.approvalID) && !hiddenFromAutomation($0.id) }.map {
      AutomationOffer(row: $0, run: id, version: rule.version, memory: latest.memoryRevision, access: latest.accessRevision)
    }
  }
}

extension Library {
  func runDueAutomations(at date: Date = .now) async {
    for project in projects where !project.automation.rules.isEmpty {
      guard !Task.isCancelled else { return }
      await project.processAutomations(at: date)
    }
  }
}
