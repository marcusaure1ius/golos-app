import Foundation

struct AgentMeeting: Equatable, Sendable {
  let date: Date
  let link: Attachment

  /// Pin the query, not only the cited rows. A newer meeting can cancel a
  /// promise while the user is reading the proposed changes.
  struct Window: Equatable, Sendable {
    let count: Int
    let rows: [AgentMeeting]

    @MainActor init(in model: Model, count: Int) throws {
      guard count > 0, case .scanned(let unavailable) = model.recordingSource.availability(model.uid) else {
        throw AgentFailure.unavailable
      }
      let sorted = (model.meetings.map { AgentMeeting(date: $0.date, link: Attachment($0)) } +
                    model.recordings.map { AgentMeeting(date: $0.date, link: Attachment($0)) })
        .sorted { $0.date > $1.date }
      if let unavailable, sorted.count < count || unavailable >= sorted[count - 1].date {
        throw AgentFailure.unavailable
      }
      if sorted.count > count && sorted[count].date == sorted[count-1].date { throw AgentFailure.stale }
      self.count = count
      rows = Array(sorted.prefix(count))
    }

    @MainActor func check(_ model: Model) throws {
      guard try Self(in: model, count: count) == self else { throw AgentFailure.stale }
    }
  }
}

struct AgentLine: Sendable {
  let text: String
  let date: Date
  let source: Attachment
  var speaker = ""

  var knownSpeaker: String {
    ["", "участники", "неизвестно", "неизвестный", "спикер", "команда"].contains(LocalQuestion.normalize(speaker)) ? "" : speaker.clean
  }

  var quote: String { knownSpeaker.isEmpty ? text : knownSpeaker + " — " + text }

  static func manual(_ meeting: Minutes) -> [Self] {
    LocalAnswerEngine.paragraphs(meeting.text).enumerated().map { index, raw in
      var link = Attachment(meeting)
      link.segmentKey = "text#\(index)"
      var text = raw.clean
      if let time = text.prefixMatch(of: #/^\[?((?:\d{1,3}:)?\d{1,2}:[0-5]\d)\]?\s+/#) {
        link.stamp = String(time.1)
        link.name += " · " + String(time.1)
        text = String(text[time.range.upperBound...])
      }
      var speaker = ""
      if let who = text.prefixMatch(of: #/^([А-ЯЁA-Z][а-яёa-z]+(?: [А-ЯЁA-Z][а-яёa-z]+)?)\s*(?::|—)\s+/#),
         !["решение", "поручение", "задача", "договорились", "отмена", "срок", "вопрос"].contains(who.1.lowercased()) {
        speaker = String(who.1)
        text = String(text[who.range.upperBound...])
      }
      return Self(text: text, date: meeting.date, source: link, speaker: speaker)
    }
  }
}

extension AgentRun {
  func describeProject() {
    var text = "**" + Self.literal(model.name) + "**"
    if !model.about.clean.isEmpty { text += "\n\n" + Self.literal(model.about) }
    text += "\n\nВстречи с расшифровкой · \(model.recordings.count + model.meetings.count)"
    text += "\nДокументы · \(model.availableDocuments.count + model.docs.count)"
    text += "\nОткрытые задачи · \(model.work.filter { $0.stage != .done }.count)"
    sections.append(text)
  }

  nonisolated static func literal(_ raw: String) -> String {
    raw.split(whereSeparator: \.isNewline).joined(separator: " ").reduce(into: "") { result, c in
      if "\\*_~\u{60}[]<>|".contains(c) { result.append("\\") }
      result.append(c)
    }
  }

  func listMeetings(count: Int) throws {
    let window = try AgentMeeting.Window(in: model, count: count)
    recent = window
    latest = window.rows
    if latest.count < count && !latest.isEmpty {
      notes.append("Доступно встреч · \(latest.count) из \(count).")
    }
    if latest.isEmpty {
      sections.append("В проекте пока нет встреч.")
    } else if !comparing {
      let rows = latest.map { meeting in
        let date = meeting.date.formatted(.dateTime.locale(Locale(identifier: "ru_RU")).day().month().hour().minute())
        return "- \(Self.literal(meeting.link.name)) · \(date) [\(cite(meeting.link))]"
      }
      sections.append(rows.joined(separator: "\n"))
    }
  }

  func listTasks(status: String) throws {
    let codes = TaskFilter.codes(in: turn.query.normalized)
    var selected = model.work.filter { !turn.selected || scope.targets.contains(.task($0.id, nil)) }
    if let linked = AgentPlan.local(turn.query) {
      guard !turn.selected, turn.scope == "Весь проект", status == linked.taskStep.argument else {
        throw AgentFailure.restricted
      }
      guard let meeting = latest.first else { return }
      selected = selected.filter { $0.linked(to: meeting.link, project: scope.project) }
    }
    validatedTasks = model.work
    tasks = selected.filter { task in
      (comparing || codes.isEmpty || codes.contains(task.code.lowercased())) &&
        (status == "all" || (status == "done") == (task.stage == .done))
    }
    if comparing || scope.update { return }
    let filter = TaskFilter(question: turn.query, now: .now)
    if codes.isEmpty && AgentPlan.local(turn.query) == nil && !turn.selected {
      let people = Set(tasks.flatMap { LocalQuestion.words(LocalQuestion.normalize($0.who)) })
      let keys = filter.assigneeTerms(among: people)
      let date = TaskDateFilter.parse(filter.text, now: filter.now)
      if case .invalid = date {
        sections.append("Проверь дату и границы периода.")
        return
      }
      tasks = tasks.filter { filter.matches($0, assigneeKeys: keys, topic: turn.query.literal, date: date,
                                             includeCompleted: status != "open") }
    }
    if tasks.isEmpty { sections.append("В выбранной области таких задач нет."); return }
    let rows = tasks.prefix(turn.query.short ? 5 : 20).map { task in
      let suffix = turn.query.short ? "" : " · " + Self.literal(task.who) + " · " + Self.literal(task.due)
      return "- **\(task.code)** \(Self.literal(task.name)) · \(task.stage.rawValue)\(suffix) [\(cite(Attachment(task)))]"
    }
    sections.append(rows.joined(separator: "\n"))
    if tasks.count > rows.count { notes.append("Показаны первые \(rows.count) из \(tasks.count) задач.") }
  }

  func readTranscripts() async throws {
    if turn.selected {
      latest = turn.targets.compactMap { ref in
        if let id = ref.recordingID, let hit = model.recordings.first(where: { $0.id == id }) {
          return AgentMeeting(date: hit.date, link: ref)
        }
        if let id = ref.meetingID, let hit = model.meetings.first(where: { $0.id == id }) {
          return AgentMeeting(date: hit.date, link: ref)
        }
        return nil
      }
      guard !latest.isEmpty else { throw AgentFailure.restricted }
    }
    for meeting in latest {
      try await validate()
      let batch: [AgentLine]
      if let id = meeting.link.recordingID, let record = model.recordings.first(where: { $0.id == id }) {
        let snapshot = try await model.readTranscript(record)
        guard !snapshot.lines.isEmpty else { throw AgentFailure.stale }
        let selected = meeting.link.segmentKey == nil ? snapshot.lines : snapshot.lines.filter {
          meeting.link.includesPassage(Attachment(record, line: $0, revision: snapshot.revision))
        }
        if selected.count > 3000 { truncated = true }
        batch = selected.prefix(3000).map { line in
          AgentLine(text: line.text, date: meeting.date,
                    source: Attachment(record, line: line, revision: snapshot.revision), speaker: line.speaker)
        }
      } else if let id = meeting.link.meetingID, let manual = model.meetings.first(where: { $0.id == id }) {
        manualTexts[id] = manual.text
        let rows = AgentLine.manual(manual).filter { meeting.link.includesPassage($0.source) }
        if rows.count > 3000 { truncated = true }
        batch = Array(rows.prefix(3000))
      } else { throw AgentFailure.stale }
      guard let pin = batch.first?.source else { throw LocalReadError.noText }
      transcriptPins.append(pin)
      try await validate()
      lines.append(contentsOf: batch)
      if comparing {
        emit(.output("Проверено встреч · \(transcriptPins.count) из \(latest.count)"))
      } else {
        let rows = batch.map { part in
          Evidence(link: part.source, title: meeting.link.name, text: part.quote, selected: true)
        }
        try await appendPassages(rows)
      }
    }
    if truncated { notes.append("Длинные встречи проверены частично. Сверь оставшиеся реплики вручную.") }
  }

  func readDocuments() async throws {
    let refs: [Attachment]
    if turn.selected {
      refs = turn.targets.filter { $0.kind == .file }
    } else if searched {
      refs = searchResults.filter { $0.kind == .file }
    } else {
      let files = model.availableDocuments.map { Attachment($0) } + model.docs.map(Attachment.init)
      refs = files.count == 1 ? files : files.filter { $0.name.count >= 3 && turn.query.text.localizedCaseInsensitiveContains($0.name) }
    }
    guard !refs.isEmpty else {
      sections.append("Прикрепи нужный документ через «+», чтобы я мог его прочитать.")
      return
    }
    var read = Set<Attachment.Identity>()
    for ref in refs where read.insert(ref.identity).inserted {
      try await validate()
      let rows: [Evidence]
      if let doc = ref.document, model.linked, let library = model.knowledge, model.availableDocuments.contains(doc) {
        let chunks = try await library.read(scope.project, doc)
        rows = chunks.map { Evidence(link: Attachment(doc, passage: $0), title: doc.title, text: $0.text, selected: true) }
      } else if ref.fromIndex, let doc = model.docs.first(where: { ref.refers(to: $0) }) {
        rows = LocalAnswerEngine.paragraphs(doc.text).enumerated().map { index, text in
          var link = ref
          link.segmentKey = "text#\(index)"
          return Evidence(link: link, title: ref.name, text: text, selected: true)
        }
      } else { throw AgentFailure.stale }
      guard model.canCite([ref]) else { throw AgentFailure.stale }
      let passages = turn.selected ? rows.filter { row in refs.contains { $0.includesPassage(row.link) } } : rows
      try await appendPassages(passages)
    }
  }

  private func appendPassages(_ rows: [Evidence]) async throws {
    let limit = turn.query.short ? 1 : 3
    // An introductory instruction about opening a file is not a search term
    // inside the file. Retain explicit literals, negation and the actual question.
    let focused = turn.query.focused(on: turn.targets)
    let query: LocalQuestion
    if focused.literal == nil,
       let lead = focused.text.range(of: #"(?i)^(?:прочитай|посмотри|открой|изучи)\s+[^.!?]{1,120}[.?!]\s+"#, options: .regularExpression),
       !focused.text[lead.upperBound...].isEmpty {
      query = LocalQuestion(String(focused.text[lead.upperBound...]), short: focused.short)
    } else { query = focused }
    let job = Task.detached(priority: .userInitiated) {
      LocalAnswerEngine.rank(query, items: rows, limit: limit)
    }
    let ranked = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    try check()
    // Never substitute the beginning of the source for a missing fact. A
    // memory proposal must refer to a passage selected by the same ranker.
    let quotes = ranked.map { ($0.source.link, $0.body) }
    guard !quotes.isEmpty else {
      sections.append("В выбранном материале не нашёл подтверждения.")
      return
    }
    for (ref, text) in quotes {
      let snippet = String(text.prefix(600)) + (text.count > 600 ? "…" : "")
      sections.append("> \(Self.literal(snippet)) [\(cite(ref))]")
    }
    try await validate()
    emit(.output(sections.joined(separator: "\n\n")))
  }

  func searchSources(_ argument: String) async throws {
    if turn.query.comparesMemoryWithSources && !turn.selected && !scope.wantsMemory {
      // Use only the versioned passages behind the selected current facts.
      // A second project-wide retrieval would just return the memory again.
      guard !memoryPassages.isEmpty else {
        sections.append("Нет доступных фрагментов для сравнения.")
        return
      }
      let quotes = memoryPassages.keys.sorted().compactMap { index -> String? in
        guard let raw = memoryPassages[index] else { return nil }
        return "> \(Self.literal(String(raw.prefix(600))))\(raw.count > 600 ? "…" : "") [\(index)]"
      }
      sections.append("**Цитаты из первоисточников**\n\n" + quotes.joined(separator: "\n\n"))
      return
    }
    let query = argument.isEmpty ? turn.query : LocalQuestion("Найди «\(argument)»", short: turn.query.short)
    let selected = turn.targets.filter { $0.kind != .task }
    guard !turn.selected || !selected.isEmpty else { throw AgentFailure.restricted }
    let request = Turn(id: turn.id, query: query, files: [], targets: selected, scope: turn.scope)
    let result = try await model.retrieve(request, materialsOnly: true)
    searched = true
    searchResults = result.sources
    try check()
    for source in result.sources {
      if let id = source.meetingID, let row = model.meetings.first(where: { $0.id == id }) {
        manualTexts[id] = row.text
      }
    }
    for source in result.sources { _ = cite(source) }
    sections.append(result.text)
    if let note = result.note { notes.append(note) }
  }

  func searchMemory(_ argument: String) async throws {
    guard scope.linked, let memory = model.knowledge?.memory else { throw AgentFailure.restricted }
    let snapshot = try await memory.read(scope.project)
    memoryRevision = snapshot.revision
    try check()
    if let conflict = model.conflictAnswer(snapshot, for: turn.query) {
      references = conflict.sources
      sections.append(conflict.text)
      return
    }
    let compare = turn.query.comparesMemoryWithSources
    if compare { sections.append("**Текущие записи в памяти проекта**") }
    var found = [String]()
    for fact in snapshot.current {
      guard !fact.text.clean.isEmpty, !fact.sources.isEmpty, fact.sources.allSatisfy({ $0.ownerID == scope.project }) else { continue }
      if !argument.isEmpty && !fact.text.localizedCaseInsensitiveContains(argument) { continue }
      if argument.isEmpty && !turn.query.wantsFact(fact) { continue }
      let links = fact.sources.compactMap(model.resolve)
      // A correction can retain the original source. Withdrawn locators
      // suppress historical raw quotes, not the current reviewed assertion.
      guard links.count == fact.sources.count else { continue }
      let citations = zip(links, fact.sources).map { link, match in
        let index = cite(link)
        if compare && !match.passage.text.clean.isEmpty {
          memoryPassages[index] = match.passage.text.clean
        }
        return "[\(index)]"
      }.joined(separator: " ")
      let text = ([fact.text] + fact.qualifications + fact.participants).map(Self.literal).joined(separator: " · ")
      let manual = fact.manual ? " · вручную" : ""
      let caveat = fact.kind == .completionClaim ? " (статус задачи не проверен)" : ""
      found.append("- **\(fact.kind.label)\(manual)** · \(text)\(caveat) \(citations)")
      if found.count >= (turn.query.short ? 2 : 6) { break }
    }
    sections.append(found.isEmpty ? "Нет подтверждённых записей в памяти по этому вопросу." : found.joined(separator: "\n"))
    if snapshot.limited || snapshot.omitted { notes.append("Некоторые записи недоступны или устарели.") }
  }
}
