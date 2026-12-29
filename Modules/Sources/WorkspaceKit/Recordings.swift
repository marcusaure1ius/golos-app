import SwiftUI

public struct WorkspaceRecording: Identifiable, Equatable, Sendable {
  public let id: String
  let name: String
  let date: Date
  var displayDate: String {
    date.formatted(.dateTime.locale(Locale(identifier: "ru_RU")).day().month(.abbreviated).year().hour().minute())
  }
  let hasAudio: Bool
  public init(id: String, name: String, date: Date, hasAudio: Bool = false) {
    self.hasAudio = hasAudio
    self.id = id
    self.name = name
    self.date = date
  }
}

public struct WorkspaceRecordingUpdate: Equatable {
  let recording: WorkspaceRecording
  let owners: Set<UUID>
  public init(recording: WorkspaceRecording, owners: Set<UUID>) {
    self.recording = recording
    self.owners = owners
  }
}

public struct WorkspaceLine: Sendable {
  public let time: String
  public let track: WorkspaceTrack?
  let speaker: String
  let text: String
  let key: String?
  public init(time: String, speaker: String, text: String, key: String? = nil, track: WorkspaceTrack? = nil) {
    self.track = track
    self.key = key
    self.time = time
    self.speaker = speaker
    self.text = text
  }
}

/// Read through the current project membership. Never persist the full library in chat state.
public struct WorkspaceRecordings {
  public enum Availability {
    case loading
    case scanned(latestUnavailable: Date?)
  }
  let list: @MainActor (UUID) -> [WorkspaceRecording]
  let availability: @MainActor (UUID) -> Availability
  let transcript: @MainActor (UUID, String) -> [WorkspaceLine]
  let loadTranscript: @MainActor (UUID, String) async throws -> [WorkspaceLine]
  let revision: (@MainActor (UUID, String) -> String?)?
  let updates: @MainActor () -> [WorkspaceRecordingUpdate]?
  let player: @MainActor (UUID, String) -> (any WorkspacePlayback)?
  public init(list: @escaping @MainActor (UUID) -> [WorkspaceRecording] = { _ in [] },
              availability: @escaping @MainActor (UUID) -> Availability = { _ in .scanned(latestUnavailable: nil) },
              transcript: @escaping @MainActor (UUID, String) -> [WorkspaceLine] = { _, _ in [] },
              loadTranscript: (@MainActor (UUID, String) async throws -> [WorkspaceLine])? = nil,
              revision: (@MainActor (UUID, String) -> String?)? = nil,
              updates: @escaping @MainActor () -> [WorkspaceRecordingUpdate]? = { nil },
              player: @escaping @MainActor (UUID, String) -> (any WorkspacePlayback)? = { _, _ in nil }) {
    self.player = player
    self.updates = updates
    self.list = list
    self.availability = availability
    self.transcript = transcript
    self.loadTranscript = loadTranscript ?? { project, id in transcript(project, id) }
    self.revision = revision
  }
}

extension Model {
  /// A timestamp/index pair may be reused after a new transcription. Do
  /// not highlight a different utterance as evidence of an earlier answer.
  func referencedLine(in lines: [WorkspaceLine]) -> Int? {
    if let digest = segmentDigest {
      guard let key = segmentKey, let part = key.split(separator: "#").first,
            let origin = Double(part), origin.isFinite else { return nil }
      let matches = lines.indices.filter { i in
        guard let item = lines[i].key?.split(separator: "#").first,
              let start = Double(item), abs(start - origin) < 0.0001 else { return false }
        return WorkspaceMemory.lineDigest(lines[i].text) == digest
      }
      return matches.count == 1 ? matches[0] : nil
    }
    // Compatibility with original links without an embedded excerpt digest.
    let matches = lines.indices.filter { i in
      if let segmentKey { return segmentKey == lines[i].key }
      return !moment.isEmpty && lines[i].time == moment
    }
    return matches.count == 1 ? matches[0] : nil
  }

  var recordings: [WorkspaceRecording] {
    recordingSource.list(uid).sorted { $0.date > $1.date }
  }

  /// Decoding and ranking a long meeting must leave the editor, stop
  /// button and project switching available, including for the latest call.
  private func quote(_ recording: WorkspaceRecording, question query: LocalQuestion, required: String? = nil,
                     selected: Attachment? = nil)
    async throws -> (text: String, source: Attachment)? {
    let snapshot = try await readTranscript(recording)
    guard !snapshot.lines.isEmpty else {
      if recordingSource.revision != nil && snapshot.revision == nil { throw LocalReadError.sourceUnavailable }
      throw LocalReadError.noText
    }
    let work = Task.detached(priority: .userInitiated) { () throws -> LocalAnswerEngine.Selection? in
      let topic = required.map { LocalQuestion($0) }
      let scope = try snapshot.scoped(to: selected ?? Attachment(recording), in: recording)
      let rows = try scope.compactMap { line -> Evidence? in
        try Task.checkCancellation()
        let text = LocalQuestion.normalize(line.text)
        guard !text.isEmpty else { return nil }
        if let literal = query.literal {
          guard LocalQuestion.containsPhrase(literal, in: text) else { return nil }
        } else if let topic, !topic.terms.isEmpty {
          let words = Set(LocalQuestion.words(text))
          guard topic.terms.contains(where: { LocalAnswerEngine.matches($0, in: words) }) else { return nil }
        }
        if query.decisions && !LocalQuestion.has(text, LocalAnswerEngine.decisionTerms) { return nil }
        return Evidence(link: line.source, title: recording.name, text: line.text, selected: true)
      }
      return LocalAnswerEngine.rank(query, items: rows, limit: 1).first
    }
    let best = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    try Task.checkCancellation()
    guard recordings.contains(recording), recordingSource.revision?(uid, recording.id) == snapshot.revision else {
      throw LocalReadError.sourceUnavailable
    }
    guard let hit = best, !hit.partial else { return nil }
    return ("Из встречи «\(recording.name)»\n\n" + LocalAnswerEngine.quote(hit.body), hit.source.link)
  }

  func meetingTopic(_ question: String) -> String? {
    let q = question.lowercased()
    return ["по слову ", "по фразе ", "про ", "о "].compactMap { marker -> String? in
      guard let range = q.range(of: " " + marker) else { return nil }
      let term = q[range.upperBound...].trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
      return term.isEmpty ? nil : term
    }.first
  }

  struct MeetingMatch {
    let text: String
    var source: Attachment?
    var note: String?
    var hasExcerptMarkup = false
  }

  private func manualMatch(_ entry: Minutes, query: String) -> MeetingMatch {
    let target = Attachment(entry)
    let hits = LocalAnswerEngine.searchLocal(LocalQuestion(query), minutes: [entry], docs: [], targets: [target])
    if let hit = hits.first {
      return .init(text: "Из встречи «\(entry.name)»\n\n" + LocalAnswerEngine.quote(hit.body),
                   source: hit.source.link, hasExcerptMarkup: true)
    }
    if entry.name.localizedCaseInsensitiveContains(query) { return .init(text: "Нашёл встречу «\(entry.name)».", source: target) }
    return .init(text: "В расшифровке «\(entry.name)» не нашёл ответа на вопрос.")
  }

  private func answerAtMeeting(_ source: Attachment, question: LocalQuestion) async throws -> MeetingMatch {
    let query = question.literal ?? meetingTopic(question.text)
    if let id = source.recordingID, let record = recordings.first(where: { $0.id == id }) {
      let required = query.flatMap { record.name.localizedCaseInsensitiveContains($0) ? nil : $0 }
      guard let match = try await quote(record, question: question, required: required) else {
        if let required { return .init(text: "В последней встрече не нашёл «\(required)».") }
        let reason = question.decisions ? "не нашёл явного решения" : question.detail.absence
        return .init(text: reason.prefix(1).uppercased() + reason.dropFirst() + " в расшифровке «\(record.name)».")
      }
      return .init(text: match.text, source: match.source, hasExcerptMarkup: true)
    }
    if let id = source.meetingID, let manual = meetings.first(where: { $0.id == id }) {
      return manualMatch(manual, query: question.text)
    }
    return .init(text: "Эта встреча больше не доступна в проекте.")
  }

  func directMeetingResponse(_ turn: Turn) async throws -> LocalAnswer? {
    let query = turn.query
    if turn.scope == "Все проекты" && !turn.selected {
      guard query.latestMeeting else { return nil }
      guard let latest = newestMeeting(acrossProjects: true) else {
        return .init(text: "В выбранных проектах пока нет расшифровок.")
      }
      let result = try await latest.owner.answerAtMeeting(latest.link, question: query)
      guard owner(latest.owner.uid) === latest.owner else { throw LocalReadError.sourceUnavailable }
      return .init(text: "**\(latest.owner.name)**\n\n" + result.text,
                   sources: result.source.map { [routed($0, in: latest.owner)] } ?? [],
                   hasExcerptMarkup: result.hasExcerptMarkup)
    }
    // An explicit selection wins over both the default scope and recency.
    if turn.targets.count == 1, let id = turn.targets.first?.recordingID {
      guard let recording = recordings.first(where: { $0.id == id }) else { throw LocalReadError.sourceUnavailable }
      let topic = meetingTopic(query.text).flatMap { recording.name.localizedCaseInsensitiveContains($0) ? nil : $0 }
      guard topic != nil || (query.decisions && query.terms.isEmpty && !query.summary) else { return nil }
      if let match = try await quote(recording, question: query, required: topic, selected: turn.targets.first) {
        return LocalAnswer(text: match.text, sources: [match.source], hasExcerptMarkup: true)
      }
      let missing = topic.map { "«\($0)»" } ?? "явного решения"
      if turn.targets.first?.hasPassage == true {
        return LocalAnswer(text: "В выбранном фрагменте не нашёл \(missing).")
      }
      return LocalAnswer(text: "Во встрече «\(recording.name)» не нашёл \(missing).")
    }
    guard turn.needsMeetingLookup(hasIndex: knowledge != nil),
          let answer = try await meetingAnswer(query.text) else { return nil }
    return LocalAnswer(text: answer.text, sources: answer.source.map { [$0] } ?? [], note: answer.note,
                       hasExcerptMarkup: answer.hasExcerptMarkup)
  }

  func meetingAnswer(_ question: String) async throws -> MeetingMatch? {
    let q = question.lowercased()
    let request = LocalQuestion(question)
    let latest = request.latestMeeting
    guard request.refersToMeeting && !request.refersToDocument else { return nil }
    let query = request.literal ?? meetingTopic(q)
    if let query, !latest {
      for minutes in meetings where minutes.matches(query) {
        let result = manualMatch(minutes, query: question)
        if result.source != nil { return result }
      }
      // This is the bounded fallback for recordings not yet in the index.
      // Finding a title alone does not answer a question about its content.
      let titleOnly = !request.decisions && !request.summary && request.detail == .general &&
        LocalQuestion.has(request.normalized, ["найди встреч", "покажи встреч", "открой встреч", "найди запис"])
      let recent = recordings
      var note: String?
      for recording in recent.prefix(10) {
        try Task.checkCancellation()
        let titleMatch = recording.name.localizedCaseInsensitiveContains(query)
        if titleMatch && titleOnly { return .init(text: "Нашёл встречу «\(recording.name)».", source: Attachment(recording), note: note) }
        do {
          if let match = try await quote(recording, question: request, required: query) {
            return .init(text: match.text, source: match.source, note: note, hasExcerptMarkup: true)
          }
        } catch is CancellationError { throw CancellationError() }
        catch {
          try Task.checkCancellation()
          note = "Часть расшифровок недоступна. Поиск охватил только доступные записи."
        }
      }
      if demo { return nil }
      if recent.count > 10 {
        note = [note, "Вне индекса проверил только десять последних записей."].compactMap { $0 }.joined(separator: " ")
      }
      return .init(text: "В доступных расшифровках не нашёл «\(query)».", note: note)
    }
    guard latest || q.contains("решил") || q.contains("договор")
      || q.contains("обсужд") || q.contains("обсуд") else { return nil }
    if let newest = newestMeeting(acrossProjects: false) {
      return try await answerAtMeeting(newest.link, question: request)
    }
    return demo ? nil : .init(text: "В проекте пока нет расшифровок. Добавь встречу в разделе «Встречи».")
  }
}

extension Turn {
  func needsMeetingLookup(hasIndex: Bool) -> Bool {
    guard !selected, query.refersToMeeting, !query.refersToDocument else { return false }
    return query.latestMeeting || (query.decisions && query.terms.isEmpty) || !hasIndex
  }
}

struct RecordingTranscript: View {
  @Environment(Model.self) private var m
  let id: String
  let scroll: ScrollViewProxy
  @Binding var player: (any WorkspacePlayback)?
  @State private var prepared: (any WorkspacePlayback)?
  @State private var lines: [WorkspaceLine] = []
  @State private var selected: Int?
  @State private var didScroll = false
  @State private var loading = true
  var body: some View {
    LazyVStack(alignment: .leading, spacing: 16) {
        MeetingPath()
        if loading {
          ProgressView("Загружаю расшифровку…").controlSize(.small)
        } else if let recording = m.recordings.first(where: { $0.id == id }), !lines.isEmpty {
          VStack(alignment: .leading, spacing: 6) {
            Text(recording.name).font(.system(size: 23, weight: .semibold))
            Text(recording.displayDate).font(.system(size: 13)).foregroundStyle(UI.muted)
          }
          Button("Прикрепить к сообщению") { m.attach(Attachment(recording)) }.buttonStyle(Pill())
          if (!m.moment.isEmpty || m.segmentDigest != nil) && selected == nil {
            Text("Расшифровка изменилась. Не удалось найти исходную реплику.").foregroundStyle(UI.muted)
          }
          Rule()
          ForEach(lines.indices, id: \.self) { i in
            let line = lines[i]
            VStack(alignment: .leading, spacing: 6) {
              if recording.hasAudio, line.canPlay(on: prepared) {
                HStack(spacing: 7) {
                  WorkspaceCue(line.time) {
                    player = m.playback(for: line, in: id, reusing: player ?? prepared)
                  }
                  Text(line.speaker).foregroundStyle(UI.muted)
                }
                .font(.system(size: 13, weight: .medium)).padding(.leading, -7)
              } else {
                Text(line.time + " · " + line.speaker + (recording.hasAudio ? " · Без аудио" : ""))
                  .font(.system(size: 13)).monospacedDigit().foregroundStyle(UI.muted)
              }
              Text(verbatim: line.text).lineSpacing(4).textSelection(.enabled)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
              .background(selected == i ? UI.blue.opacity(0.08) : Color.clear,
                          in: RoundedRectangle(cornerRadius: 10))
              .accessibilityElement(children: .contain)
              .accessibilityAddTraits(selected == i ? .isSelected : [])
              .accessibilityLabel(selected == i ? "Цитата из встречи, \(line.time)" : line.time)
              .id(i)
          }
        } else {
          Text("Расшифровка недоступна в этом проекте.").foregroundStyle(UI.muted)
        }
    }.task(id: id) {
      loading = true
      defer { if !Task.isCancelled { loading = false } }
      guard let recording = m.recordings.first(where: { $0.id == id }),
            let result = try? await m.readTranscript(recording), !Task.isCancelled else { return }
      lines = result.lines
      selected = m.referencedLine(in: lines)
      // Only open audio for a displayed transcript, never while searching
      // hundreds of recordings for a chat answer.
      if !lines.isEmpty, m.recordings.contains(where: { $0.id == id && $0.hasAudio }) {
        prepared = m.recordingSource.player(m.uid, id)
      }
    }
    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
      // A task yield can run before SwiftUI has registered the row anchors.
      guard !didScroll, size.height > 0, let index = selected else { return }
      didScroll = true
      scroll.scrollTo(index, anchor: .center)
    }
  }
}
