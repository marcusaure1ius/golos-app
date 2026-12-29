import Foundation

extension LocalQuestion {
  var requestsBrief: Bool {
    guard literal == nil, !memoryOnly, !refersToDocument, !refersToMeeting else { return false }
    return Self.has(normalized, ["обзор проекта", "обзор по проекту", "сводка по проекту", "сводку по проекту",
      "контекст проекта", "что известно о проекте", "что ты знаешь о проекте", "статус проекта",
      "как дела в проекте", "как продвигается проект", "итоги по проекту"])
  }
}

/// One turn, one bounded projection. Nothing is pulled from old answers, nor is
/// a copy of the projection stored in a second cache. Reserve a row only when
/// all its citations fit so a shortened answer can never orphan a claim.
struct ProjectBrief {
  struct Pin {
    let name: String, about: String
    let recordings: [WorkspaceRecording]
    let meetings: [Minutes]
    @MainActor init(_ model: Model) {
      name = model.name
      about = model.about
      recordings = model.recordings
      meetings = model.meetings
    }
    @MainActor func matches(_ model: Model) -> Bool {
      name == model.name && about == model.about && recordings == model.recordings &&
      meetings.elementsEqual(model.meetings) { a,b in
        a.id == b.id && a.name == b.name && a.text == b.text && a.date == b.date
      }
    }
  }

  private(set) var lines = [String]()
  private(set) var refs = [Attachment]()
  var limited = false
  private var bytes = 0

  mutating func include(_ conflict: LocalAnswer) {
    guard refs.isEmpty, conflict.sources.count <= 12, conflict.text.utf8.count + bytes + 2 < 11_000 else { limited = true; return }
    refs = conflict.sources
    bytes += conflict.text.utf8.count + 2
    lines.append(conflict.text)
  }

  mutating func row(_ label: String, _ body: String, _ links: [Attachment] = []) {
    var next = refs
    var suffix = ""
    for ref in links {
      if !next.contains(ref) { next.append(ref) }
      guard let i = next.firstIndex(of: ref) else { return }
      suffix += " [\(i + 1)]"
    }
    let raw = AgentRun.literal(String(body.prefix(400)))
    let short = raw.utf8.count > 800 || body.count > 400
    var text = ""
    for c in raw {
      guard text.utf8.count + c.utf8.count <= 800 else { break }
      text.append(c)
    }
    let line = "**\(label)** · " + text + (short ? "…" : "") + suffix
    guard bytes + line.utf8.count + 2 <= 12_288, next.count <= 12 else { limited = true; return }
    bytes += line.utf8.count + 2
    lines.append(line)
    refs = next
  }
}

extension AgentRun {
  func projectBrief() async throws {
    var brief = ProjectBrief()
    let whole = !turn.selected && turn.scope == "Весь проект"
    guard turn.selected || whole || turn.scope == "Только задачи" else { throw AgentFailure.restricted }
    if whole { briefPin = ProjectBrief.Pin(model) }
    if whole || turn.targets.contains(where: { $0.taskID != nil }) || turn.scope == "Только задачи" { validatedTasks = model.work }
    if whole {
      brief.row("Проект", model.name + (model.about.clean.isEmpty ? "" : " — " + model.about.clean))
    }

    let picked = turn.targets
    let needsMemory = whole || picked.contains { $0.agentSource != nil }
    let snapshot = try await (needsMemory && scope.linked ? model.knowledge?.memory : nil)?.read(scope.project)
    try check()
    memoryRevision = snapshot?.revision
    if let snapshot, let conflict = model.conflictAnswer(snapshot, for: turn.query, selected: turn.targets) {
      // The conflict text already has stable, verified indices. Start with
      // those references before adding the remaining context.
      brief.include(conflict)
    }
    if turn.selected {
      for target in picked {
        try await appendBriefItem(target, to: &brief, memory: snapshot, explicit: true)
      }
      notes.append("Учитываю только выбранные материалы, в порядке прикрепления. Для каждого показан фрагмент или актуальная запись.")
    } else {
      let open = model.work.filter { $0.stage != .done }
      let limit = whole ? (turn.query.short ? 2 : 4) : (turn.query.short ? 5 : 12)
      for task in open.prefix(limit) {
        try await appendBriefItem(Attachment(task), to: &brief, memory: nil, explicit: false)
      }
      if open.count > limit { brief.limited = true }
      if !whole {
        notes.append("Область «Только задачи». Показаны текущие исполнители и сроки открытых задач.")
      } else {
        if let snapshot {
          var count = 0
          for fact in snapshot.current {
            guard let links = model.verifiedLinks(for: fact) else { continue }
            guard count < (turn.query.short ? 1 : 3) else { brief.limited = true; break }
            brief.row(fact.kind.label, fact.presentation, links)
            count += 1
          }
          if snapshot.omitted || snapshot.limited { brief.limited = true }
        }
        let latest = (model.meetings.map { AgentMeeting(date: $0.date, link: Attachment($0)) } +
                      model.recordings.map { AgentMeeting(date: $0.date, link: Attachment($0)) })
          .sorted { $0.date > $1.date }
        let docs = model.availableDocuments.map { Attachment($0) } + model.docs.filter { $0.revision != nil }.map(Attachment.init)
        for group in [latest.map(\.link), docs] {
          let candidates = group.filter { link in !brief.refs.contains { $0.identity == link.identity } }
          let count = turn.query.short ? 1 : 2
          if candidates.count > count { brief.limited = true }
          for link in candidates.prefix(count) {
            try await appendBriefItem(link, to: &brief, memory: snapshot, explicit: false)
          }
        }
        notes.append("Весь проект. Учитываю цель, открытые задачи и исполнителей, актуальные записи памяти, последние встречи и документы проекта.")
      }
    }
    if brief.limited { notes.append("Показана часть материалов. Прикрепи нужные источники для подробностей.") }
    try check()
    references = brief.refs
    sections = brief.lines.isEmpty ? ["В выбранной области пока нет данных для сводки."] : brief.lines
  }

  private func appendBriefItem(_ link: Attachment, to brief: inout ProjectBrief,
                               memory: WorkspaceMemory.Snapshot?, explicit: Bool) async throws {
    try check()
    if let id = link.taskID, let task = model.work.first(where: { $0.id == id }) {
      brief.row(task.code, [task.name, task.stage.rawValue, task.who, task.due].filter { !$0.isEmpty }.joined(separator: " · "), [Attachment(task)])
      return
    }
    if let id = link.meetingID, let meeting = model.meetings.first(where: { $0.id == id }) {
      let rows = AgentLine.manual(meeting)
      guard let line = rows.first(where: { link.includesPassage($0.source) }) else {
        if link.segmentKey != nil { throw AgentFailure.stale }
        throw LocalReadError.noText
      }
      manualTexts[id] = meeting.text
      brief.row("Встреча", meeting.name + " — " + line.quote, [line.source])
      return
    }
    if let doc = model.docs.first(where: { link.refers(to: $0) }) {
      var ref = Attachment(doc)
      let paragraphs = LocalAnswerEngine.paragraphs(doc.text)
      if let key = link.segmentKey {
        guard let index = paragraphs.indices.first(where: { "text#\($0)" == key }) else { throw AgentFailure.stale }
        ref.segmentKey = key
        brief.row("Документ", ref.name + " — " + paragraphs[index], [ref])
        return
      }
      ref.segmentKey = paragraphs.isEmpty ? nil : "text#0"
      let fragment = paragraphs.first ?? ""
      brief.row("Документ", ref.name + (fragment.isEmpty ? "" : " — " + fragment), [ref])
      return
    }
    if explicit, let memory {
      // An explicit selection asks for its actual passage. Only a deliberate
      // correction can supersede that passage, never an inferred summary.
      for fact in memory.current where fact.manual {
        guard let links = model.verifiedLinks(for: fact),
              links.allSatisfy({ link.includesPassage($0) }) else { continue }
        brief.row(fact.kind.label, link.name + " — " + fact.presentation, links)
        return
      }
    }
    let withdrawn = memory?.withdrawn ?? []
    if let doc = link.document, model.availableDocuments.contains(doc), let knowledge = model.knowledge {
      if explicit && memory?.limited != true {
        let parts = try await knowledge.read(scope.project, doc)
        try check()
        if let part = parts.first(where: { chunk in
          (link.segmentKey == nil || chunk.id == link.segmentKey) &&
          !withdrawn.contains { $0.covers(Attachment(doc, passage: chunk)) }
        }) {
          brief.row("Документ", doc.title + " — " + part.text, [Attachment(doc, passage: part)])
          return
        }
      }
      brief.row("Документ", doc.title, [Attachment(doc)])
      return
    }
    if let id = link.recordingID, let entry = model.recordings.first(where: { $0.id == id }) {
      if explicit && memory?.limited != true {
        let read = try await model.readTranscript(entry)
        try check()
        if let line = read.lines.first(where: { line in
          let source = Attachment(entry, line: line, revision: read.revision)
          return link.includesPassage(source) && !withdrawn.contains { $0.covers(source) }
        }) {
          let ref = Attachment(entry, line: line, revision: read.revision)
          let part = AgentLine(text: line.text, date: entry.date, source: ref, speaker: line.speaker)
          brief.row("Встреча", entry.name + " — " + part.quote, [ref])
          return
        }
      }
      brief.row("Встреча", entry.name + " · " + entry.displayDate, [Attachment(entry)])
      return
    }
    throw AgentFailure.stale
  }
}

extension Model {
  func verifiedLinks(for fact: WorkspaceMemory.Fact) -> [Attachment]? {
    guard !fact.text.clean.isEmpty, !fact.sources.isEmpty, fact.sources.allSatisfy({ $0.ownerID == uid }) else { return nil }
    let links = fact.sources.compactMap(resolve)
    return links.count == fact.sources.count && canCite(links) ? links : nil
  }
}
