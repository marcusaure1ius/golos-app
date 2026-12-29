import Foundation

extension LocalAnswerEngine {
  static func searchLocal(_ query: LocalQuestion, minutes: [Minutes], docs: [LocalDoc],
                          targets: [Attachment]) -> [Selection] {
    var choices = [Selection]()
    for item in minutes.sorted(by: { $0.date > $1.date }) {
      if Task.isCancelled { break }
      let selected = targets.contains { $0.meetingID == item.id }
      guard targets.isEmpty || selected else { continue }
      let blocks = paragraphs(item.text).enumerated().map { index, body in
        var link = Attachment(item)
        link.segmentKey = "text#\(index)"
        return Evidence(link: link, title: item.name, text: body, selected: selected)
      }
      let passages = selected ? blocks.filter { row in targets.contains { $0.includesPassage(row.link) } } : blocks
      choices += rank(query, items: passages, limit: selected || query.summary ? 4 : 2)
    }
    for doc in docs {
      if Task.isCancelled { break }
      let selected = targets.contains { $0.refers(to: doc) }
      guard targets.isEmpty || selected else { continue }
      let blocks = paragraphs(doc.text).enumerated().map { index, body in
        var link = Attachment(doc)
        link.segmentKey = "text#\(index)"
        return Evidence(link: link, title: doc.url.lastPathComponent, text: body, selected: selected)
      }
      let passages = selected ? blocks.filter { row in targets.contains { $0.includesPassage(row.link) } } : blocks
      choices += rank(query, items: passages, limit: selected || query.summary ? 4 : 2)
    }
    return choices
  }
}

extension Model {
  func retrieve(_ turn: Turn, materialsOnly: Bool = false) async throws -> LocalAnswer {
    if !materialsOnly, let direct = try await directMeetingResponse(turn) { return direct }
    var notes = [String]()
    var withdrawn = Set<WorkspaceMemory.WithdrawnSource>()
    // Project decisions must honour manual corrections even when an agent
    // chose source search. Historical readings of a named attachment stay literal.
    if let brief = try await memoryAnswer(turn, notices: &notes, withdrawn: &withdrawn) { return brief }
    let query = turn.query
    let group = turn.scope == "Все проекты" && !turn.selected
    let projects = group ? host?.projects.filter { $0.linked } ?? [self] : [self]
    let groupIDs = Set(projects.map(\.uid))
    let snapshot = projects.map { ($0.uid, $0.name, $0.meetings, $0.docs) }
    let local = Task.detached(priority: .userInitiated) {
      snapshot.flatMap { id, name, minutes, docs in
        let rows = LocalAnswerEngine.searchLocal(query, minutes: minutes, docs: docs, targets: turn.targets)
        guard group else { return rows }
        return rows.map { row in
          var link = row.source.link
          link.name = name + " · " + link.name
          link.ownerID = id
          var copy = row
          copy.source = Evidence(link: link, title: link.name, text: row.source.text)
          return copy
        }
      }
    }
    defer { local.cancel() }
    var candidates = [Evidence]()
    if turn.selected {
      var failures = [String]()
      for source in turn.targets {
        try Task.checkCancellation()
        do {
          let parts = try await evidence(from: source)
          candidates.append(contentsOf: parts.filter { source.includesPassage($0.link) })
        } catch is CancellationError { throw CancellationError() }
        catch {
          let message = (error as? LocalizedError)?.errorDescription ?? "Не удалось прочитать источник."
          if turn.targets.count == 1 { throw error }
          failures.append("«\(source.name)». \(message)")
        }
      }
      notes = failures
    } else {
      if linked, let provider = knowledge, let key = query.lookupText {
        do {
          let request = WorkspaceLookup(key, question: query.text)
          let result: WorkspaceMatches
          if group {
            guard let lookup = provider.groupLookup else { throw LocalReadError.sourceUnavailable }
            result = try await lookup(groupIDs, request)
          } else { result = try await provider.lookup(uid, request) }
          let links = try await resolvedMatches(result.entries, within: groupIDs)
          for (n, match) in result.entries.enumerated() {
            guard var link = links[n] else { continue }
            if group && link.ownerID == nil {
              link.name = name + " · " + link.name
              link.ownerID = uid
            }
            candidates.append(Evidence(link: link, title: group ? link.name : link.document?.title ?? link.name,
                                       text: match.passage.text, semantic: match.semantic, semanticLead: match.semanticLead, rank: n))
          }
          if result.incomplete || candidates.count < result.entries.count {
            notes.append("Поиск охватил не все материалы.")
          }
        } catch is CancellationError { throw CancellationError() }
        catch {
          if !projects.contains(where: { !$0.docs.isEmpty || !$0.meetings.isEmpty || !$0.recordings.isEmpty }) { throw error }
          notes.append("Не удалось проверить индекс библиотеки. Показываю доступные материалы.")
        }
      }
      let names = availableDocuments.filter { doc in
        query.normalized.contains(LocalQuestion.normalize(doc.filename)) ||
          (doc.title.count >= 3 && query.normalized.contains(LocalQuestion.normalize(doc.title)))
      }
      // A summary or a filename may contain no searchable words in the body.
      // Only open explicitly named files, or the unique document for a summary.
      if let provider = knowledge, linked, !group, !query.refersToMeeting || query.refersToDocument {
        let selected = names.isEmpty && availableDocuments.count == 1 && query.summary &&
          LocalQuestion.has(query.normalized, ["документ", "файл"]) ? availableDocuments : Array(names.prefix(3))
        for doc in selected where !candidates.contains(where: { $0.link.document?.id == doc.id }) {
          let passages = try await provider.read(uid, doc)
          candidates.append(contentsOf: passages.map {
            Evidence(link: Attachment(doc, passage: $0), title: doc.title, text: $0.text, selected: true)
          })
        }
      }
    }
    try Task.checkCancellation()
    let projectQuery = query.asksProjectMemory && !turn.selected && turn.scope == "Весь проект" && linked && !demo
    // The index can be unavailable or still catching up with a new recording.
    // Fall back only inside this project, on a small bounded set of sources.
    if projectQuery {
      candidates.removeAll { item in withdrawn.contains { $0.covers(item.link) } }
    }
    if projectQuery && (candidates.isEmpty || candidates.allSatisfy(\.semantic)) {
      let calls = recordings
      for recording in calls.prefix(3) {
        try Task.checkCancellation()
        let snapshot = try await readTranscript(recording)
        let lines = snapshot.lines
        for line in lines.prefix(800) where !line.text.clean.isEmpty {
          let link = Attachment(recording, line: line, revision: snapshot.revision)
          guard !withdrawn.contains(where: { $0.covers(link) }) else { continue }
          candidates.append(Evidence(link: link, title: recording.name, text: line.text))
        }
        if lines.count > 800 || calls.count > 3 {
          let warning = "Поиск по расшифровкам охватил только часть реплик."
          if !notes.contains(warning) { notes.append(warning) }
        }
      }
    }
    let corpus = candidates
    let scored = Task.detached(priority: .userInitiated) {
      guard turn.targets.count > 1 else {
        return LocalAnswerEngine.rank(query, items: corpus, limit: 8)
      }
      // A long transcript must not use the entire ranking budget before
      // another explicit selection gets even one chance to be represented.
      let groups = Dictionary(grouping: corpus) { $0.link.identity }
      return turn.targets.flatMap { target in
        LocalAnswerEngine.rank(query, items: groups[target.identity] ?? [], limit: 1)
      }
    }
    let hits = await withTaskCancellationHandler {
      let selected = await scored.value
      return selected + (await local.value)
    } onCancel: {
      scored.cancel()
      local.cancel()
    }
    try Task.checkCancellation()
    if !materialsOnly, hits.isEmpty, !turn.selected, !group, !projectQuery, !recordings.isEmpty,
       !turn.needsMeetingLookup(hasIndex: knowledge != nil),
       let result = try await meetingAnswer(query.text) {
      if let note = result.note { notes.append(note) }
      if let source = result.source {
        return LocalAnswer(text: result.text, sources: [source], note: notes.isEmpty ? nil : notes.joined(separator: " "),
                           hasExcerptMarkup: result.hasExcerptMarkup)
      }
    }
    let matching = projectQuery && !query.memoryTerms.isEmpty
      ? hits.filter { query.fitsMemoryTopic($0.source.title + " " + $0.source.text) } : hits
    if projectQuery && !withdrawn.isEmpty && !matching.contains(where: { !$0.partial }) {
      return LocalAnswer(text: "Не нашёл подтверждения в действующих материалах проекта.",
                         note: notes.joined(separator: " "), memoryProjectID: uid)
    }
    if turn.targets.count == 1, turn.targets[0].recordingID != nil, notes.isEmpty,
       let result = LocalAnswerEngine.adjacentContext(for: query, hits: matching, transcript: corpus) {
      return result
    }
    return compose(turn, hits: matching, notes: notes)
  }

  private func evidence(from source: Attachment) async throws -> [Evidence] {
    if let doc = source.document {
      guard linked, let knowledge, availableDocuments.contains(doc) else { throw LocalReadError.sourceUnavailable }
      let chunks = try await knowledge.read(uid, doc)
      guard !chunks.isEmpty else { throw LocalReadError.noText }
      return chunks.map { Evidence(link: Attachment(doc, passage: $0), title: doc.title, text: $0.text, selected: true) }
    }
    if let url = source.url {
      guard !WorkspaceStorage.isHistory(url, at: host?.url) else { throw LocalReadError.sourceUnavailable }
      if source.fromIndex {
        guard let doc = docs.first(where: { source.refers(to: $0) }) else { throw LocalReadError.sourceUnavailable }
        guard !doc.text.isEmpty else { throw LocalReadError.noText }
        return []
      }
      guard url.isFileURL else { throw LocalReadError.unsupported }
      guard let knowledge else { throw LocalReadError.unsupported }
      let chunks = try await knowledge.extract(url)
      guard !chunks.isEmpty else { throw LocalReadError.noText }
      return chunks.map { Evidence(link: source, title: source.name, text: $0.text, selected: true) }
    }
    if let id = source.recordingID {
      guard let record = recordings.first(where: { $0.id == id }) else { throw LocalReadError.sourceUnavailable }
      let snapshot = try await readTranscript(record)
      let lines = snapshot.lines
      guard !lines.isEmpty else { throw LocalReadError.noText }
      return lines.map { line in
        let link = Attachment(record, line: line, revision: snapshot.revision)
        return Evidence(link: link, title: record.name, text: line.speaker + " — " + line.text, selected: true)
      }
    }
    if let id = source.meetingID {
      guard meetings.contains(where: { $0.id == id }) else { throw LocalReadError.sourceUnavailable }
      return []
    }
    if let id = source.taskID {
      guard let task = taskOwner(source)?.work.first(where: { $0.id == id }) else {
        throw LocalReadError.sourceUnavailable
      }
      return [Evidence(link: source, title: task.code + " " + task.name, text: task.contextText, selected: true)]
    }
    guard demo else { throw LocalReadError.sourceUnavailable }
    if source.kind == .meeting {
      return Sample.lines.map {
        Evidence(link: .talk($0.0), title: Detail.meeting.title, text: $0.1 + " — " + $0.2, selected: true)
      }
    }
    if source.kind == .doc {
      return [Evidence(link: Attachment(.doc), title: Detail.doc.title, text: Sample.document, selected: true)]
    }
    return []
  }

  func compose(_ turn: Turn, hits: [LocalAnswerEngine.Selection], notes: [String]) -> LocalAnswer {
    var extra = notes
    let q = turn.query
    let scope = turn.selected ? "В выбранных материалах" : turn.scope == "Все проекты" ? "В проектах" : "В проекте «\(name)»"
    let ranked = hits.sorted { a, b in
      if a.partial != b.partial { return !a.partial }
      return a.score == b.score ? a.ordinal < b.ordinal : a.score > b.score
    }
    let definite = ranked.filter { !$0.partial }
    var unique = [Attachment.Identity: Set<String>]()
    var selected = (definite.isEmpty || turn.targets.count > 1 ? ranked : definite).filter {
      unique[$0.source.link.identity, default: []].insert(LocalQuestion.normalize($0.body)).inserted
    }
    if selected.isEmpty {
      let first = q.when && q.detail == .general && q.literal == nil ? "не нашёл подтверждения срока" :
        (q.decisions ? "не нашёл явного решения" : q.detail.absence)
      let details = turn.selected ? "Попробуй уточнить фразу или выбери другой источник."
        : "Попробуй указать ключевые слова или прикрепить источник через **+**."
      return LocalAnswer(text: "\(scope) \(first). \(details)", note: extra.isEmpty ? nil : extra.joined(separator: "\n"))
    }
    if definite.isEmpty && q.decisions { extra.append("В этом фрагменте нет явного решения.") }
    if turn.targets.count > 1 {
      var used = Set<Attachment.Identity>()
      let onePerSource = selected.filter { used.insert($0.source.link.identity).inserted }
      if onePerSource.count < turn.targets.count {
        extra.append("Нашёл совпадения не во всех выбранных материалах.")
      }
      selected = Array(onePerSource.prefix(8))
      if onePerSource.count > 8 { extra.append("Показываю восемь наиболее подходящих источников.") }
    } else {
      selected = Array(selected.prefix(q.short ? 1 : (q.summary ? 4 : 3)))
    }
    return LocalAnswerEngine.answer(selected, files: turn.files, note: extra.isEmpty ? nil : extra.joined(separator: "\n"))
  }
}
