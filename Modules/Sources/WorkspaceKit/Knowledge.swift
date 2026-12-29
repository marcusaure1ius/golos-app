import SwiftUI

/// Version-pinned references, never a path to a private source or a second copy
/// of its text. The host revalidates membership before resolving each reference.
public struct WorkspaceDocument: Codable, Identifiable, Hashable, Sendable {
  public let id: UUID
  public let version: UUID
  public let title: String
  public let filename: String

  public init(id: UUID, version: UUID, title: String, filename: String) {
    self.id = id
    self.version = version
    self.title = title
    self.filename = filename
  }
}

public struct WorkspacePassage: Identifiable, Hashable, Sendable {
  public let id: String
  public let location: String
  public let text: String
  /// The original chunk is read only by the viewer to resolve old citations.
  /// It is never a second search result, attachment or generation excerpt.
  public struct Original: Hashable, Sendable {
    let text: String
    let location: String
    public init(text: String, location: String) {
      self.text = text
      self.location = location
    }
  }
  let original: Original?
  public init(id: String, location: String, text: String, original: Original? = nil) {
    self.id = id
    self.location = location
    self.text = text
    self.original = original
  }
}

public struct WorkspaceMatch: Sendable {
  public enum Source: Sendable {
    case document(WorkspaceDocument)
    case recording(id: String, start: Double?)
  }
  public let source: Source
  public let ownerID: UUID?
  public let passage: WorkspacePassage
  let highlight: DocumentHighlight?
  public let semantic: Bool
  public let semanticLead: Bool
  let transcriptRevision: String?
  public init(source: Source, passage: WorkspacePassage, semantic: Bool, ownerID: UUID? = nil,
              semanticLead: Bool = false, excerpt: String? = nil, transcriptRevision: String? = nil) {
    self.transcriptRevision = transcriptRevision
    if case .document(let file) = source, let excerpt {
      highlight = DocumentHighlight(in: passage.text, excerpt: excerpt, filename: file.filename)
    } else { highlight = nil }
    self.semanticLead = semanticLead
    self.ownerID = ownerID
    self.source = source
    self.passage = passage
    self.semantic = semantic
  }
}

public struct WorkspaceMatches: Sendable {
  public let entries: [WorkspaceMatch]
  public let incomplete: Bool
  public let comparedWindows: Int
  public init(entries: [WorkspaceMatch], incomplete: Bool = false, comparedWindows: Int = 0) {
    self.comparedWindows = comparedWindows
    self.entries = entries
    self.incomplete = incomplete
  }
}

public enum WorkspaceSourceKind: Sendable { case document, meeting }

/// SQL needs prefixes; the local sentence encoder needs the original words.
/// The search field supplies identical text to both by default.
public struct WorkspaceLookup: Sendable {
  public let words: String
  public let question: String?
  public let material: WorkspaceSourceKind?
  public init(_ words: String, question: String? = nil) {
    self.words = words
    self.question = question
    self.material = question.flatMap { LocalQuestion($0).material }
  }
}

public struct WorkspaceKnowledge {
  let constance: WorkspaceConstance?
  let agent: WorkspaceAgentService?
  let generation: WorkspaceGeneration?
  let memory: WorkspaceMemory?
  let read: @Sendable (UUID, WorkspaceDocument) async throws -> [WorkspacePassage]
  let lookup: @Sendable (UUID, WorkspaceLookup) async throws -> WorkspaceMatches
  let groupLookup: (@Sendable (Set<UUID>, WorkspaceLookup) async throws -> WorkspaceMatches)?
  let extract: @Sendable (URL) async throws -> [WorkspacePassage]
  let folderText: (@Sendable (URL) async throws -> String)?
  let enqueue: @MainActor (UUID, [URL]) async -> Void

  public init(
    read: @escaping @Sendable (UUID, WorkspaceDocument) async throws -> [WorkspacePassage],
    lookup: @escaping @Sendable (UUID, WorkspaceLookup) async throws -> WorkspaceMatches,
    extract: @escaping @Sendable (URL) async throws -> [WorkspacePassage],
    groupLookup: (@Sendable (Set<UUID>, WorkspaceLookup) async throws -> WorkspaceMatches)? = nil,
    generation: WorkspaceGeneration? = nil,
    agent: WorkspaceAgentService? = nil,
    constance: WorkspaceConstance? = nil,
    memory: WorkspaceMemory? = nil,
    folderText: (@Sendable (URL) async throws -> String)? = nil,
    enqueue: @escaping @MainActor (UUID, [URL]) async -> Void
  ) {
    self.read = read
    self.lookup = lookup
    self.groupLookup = groupLookup
    self.extract = extract
    self.folderText = folderText
    self.generation = generation
    self.constance = constance
    self.agent = agent
    self.memory = memory
    self.enqueue = enqueue
  }
}

extension Attachment {
  init(_ document: WorkspaceDocument, passage: WorkspacePassage? = nil) {
    self.init(.file)
    self.document = document
    self.segmentKey = passage?.id
    self.stamp = passage?.location
    self.name = document.title + (passage.map { " · " + $0.location } ?? "")
  }
}

extension Library {
  func syncDocuments(_ index: [UUID: [WorkspaceDocument]]) {
    documentIndex = index
    for owner in projects {
      owner.availableDocuments = owner.linked ? index[owner.uid] ?? [] : []
    }
  }
}

public struct ProjectImportAction {
  let perform: @MainActor ([URL]) -> Void
  @MainActor public func callAsFunction(_ urls: [URL]) { perform(urls) }
}

extension EnvironmentValues {
  @Entry public var workspaceImport: ProjectImportAction? = nil
  @Entry var workspaceSourceActions: SourceActions? = nil
}

struct DocumentPassageView: View {
  let text: String
  let filename: String
  let selected: Bool
  let highlight: DocumentHighlight?

  var body: some View {
    if let display = WorkspaceTable.Display(text, filename: filename, highlight: highlight) {
      WorkspaceGrid(rows: display.rows, selected: display.selectedRows) { Text(verbatim: $0) }
        .textSelection(.enabled)
    } else if selected, let range = highlight?.range(in: text) {
      Text(marked(range)).lineSpacing(5).textSelection(.enabled)
    } else {
      Text(verbatim: text).lineSpacing(5).textSelection(.enabled)
    }
  }

  private func marked(_ range: Range<String.Index>) -> AttributedString {
    var quote = AttributedString(String(text[range]))
    quote.backgroundColor = UI.blue.opacity(0.14)
    return AttributedString(String(text[..<range.lowerBound])) + quote + AttributedString(String(text[range.upperBound...]))
  }
}

struct LibraryDocumentPage: View {
  @Environment(Model.self) var m
  let attachment: Attachment
  let scroll: ScrollViewProxy
  @State private var selection = DocumentSelection()
  @State private var error: String?
  @State private var loading = true

  var body: some View {
    let visible = m.availableDocuments.contains { $0 == attachment.document }
    VStack(alignment: .leading, spacing: 15) {
      Button { m.open(.files) } label: {
        GlyphLabel(m.name + " › Источники", systemImage: "books.vertical")
      }.foregroundStyle(UI.muted)
      if let document = attachment.document, visible, m.linked {
        Text(document.title).font(.system(size: 22, weight: .semibold))
        Text(document.filename).foregroundStyle(UI.muted)
        Button("Обсудить в чате") { m.attach(Attachment(document)) }.buttonStyle(Pill())
        Rule()
        if let error {
          Text(error).foregroundStyle(UI.muted)
        } else if loading {
          ProgressView("Открываю документ…").controlSize(.small)
        } else {
          LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(selection.passages) { part in
              let selected = part.id == selection.id
              VStack(alignment: .leading, spacing: 6) {
                Text(part.location).foregroundStyle(selected ? UI.blue : UI.muted)
                  .font(.system(size: 13, weight: .medium))
                DocumentPassageView(text: part.text, filename: document.filename, selected: selected,
                                    highlight: selected ? selection.highlight : nil)
              }
              .frame(maxWidth: .infinity, alignment: .leading).padding(12)
              .background(selected && selection.highlight?.range(in: part.text) == nil
                            ? UI.blue.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
              .id(part.id)
            }
          }
        }
      } else {
        Text("Эта версия больше не доступна в проекте. Открой источники, чтобы выбрать актуальный документ.")
          .foregroundStyle(UI.muted).lineSpacing(4)
      }
    }
    .task(id: visible) {
      guard visible, let document = attachment.document, let provider = m.knowledge else { return }
      loading = true
      error = nil
      do {
        let chunks = try await provider.read(m.uid, document)
        try Task.checkCancellation()
        guard !chunks.isEmpty, attachment.segmentKey == nil || chunks.contains(where: { $0.id == attachment.segmentKey }) else {
          error = "Фрагмент не найден в этой версии документа."
          return
        }
        let resolved = DocumentSelection.resolve(chunks, id: attachment.segmentKey,
          highlight: attachment.documentHighlight, filename: document.filename)
        selection = resolved
        loading = false
        if let id = resolved.id, let target = resolved.passages.first(where: { $0.id == id }) {
          let y = resolved.highlight?.verticalAnchor(in: target.text, filename: document.filename) ?? 0
          try await Task.sleep(for: .milliseconds(80))
          scroll.scrollTo(id, anchor: UnitPoint(x: 0.5, y: y))
        }
      } catch is CancellationError { return }
      catch { self.error = error.localizedDescription }
    }
  }
}

extension Model {
  /// Bind a search result to the exact document revision or transcript segment.
  /// Never point a deleted hit to a similarly titled material.
  func resolve(_ match: WorkspaceMatch) -> Attachment? {
    if let id = match.ownerID, id != uid {
      guard let project = owner(id), let ref = project.resolveHere(match) else { return nil }
      return routed(ref, in: project)
    }
    return resolveHere(match)
  }

  private func resolveHere(_ match: WorkspaceMatch) -> Attachment? {
    switch match.source {
    case .document(let document):
      guard let current = availableDocuments.first(where: { $0.id == document.id && $0.version == document.version }) else {
        return nil
      }
      var link = Attachment(current, passage: match.passage)
      link.documentHighlight = match.highlight
      return link
    case let .recording(id, _):
      guard let recording = recordings.first(where: { $0.id == id }) else { return nil }
      let revision = recordingSource.revision?(uid, id)
      guard recordingSource.revision == nil || revision != nil else { return nil }
      let lines = recordingSource.transcript(uid, id)
      guard revision == recordingSource.revision?(uid, id) else { return nil }
      return TranscriptMatches(lines: lines, indexed: false).link(match, in: recording, revision: revision)
    }
  }
}
