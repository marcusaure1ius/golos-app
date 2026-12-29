import SwiftUI

/// Routes carry identifiers, never document content or credentials.
public enum WorkspaceDestination: Hashable {
  case preferences(PreferencePage)
  case permissions(Set<UUID>, UUID?)
  case meetings, unassigned, sources, project(UUID), projectSources(UUID), memory(UUID)
}

public struct WorkspaceProject: Identifiable, Equatable {
  public let id: UUID
  public let name: String
  public let localName: String
  public let parentID: UUID?
  public init(id: UUID, name: String, localName: String? = nil, parentID: UUID? = nil) {
    self.parentID = parentID
    self.id = id
    self.name = name
    self.localName = localName ?? name
  }
}

/// Session-only state for one visit. Survives opening settings, but never
/// serializes search text or keeps an old recording after a scope change.
@MainActor @Observable public final class WorkspaceNavigation {
  public var meetingID: String? {
    didSet {
      if oldValue != meetingID {
        showsMeetingMemory = false
        memorySection = nil
      }
    }
  }
  public var showsMeetingMemory = false
  public var memorySection: String?
  public var documentID: UUID? {
    didSet {
      if oldValue != documentID { documentVersionID = nil }
      if documentID != nil { localSourceID = nil }
    }
  }
  public var localSourceID: WorkspaceMaterial.ID? {
    didSet { if localSourceID != nil { documentID = nil } }
  }
  public var documentVersionID: UUID?
  public var meetingQuery = ""
  public var documentQuery = ""
  public var showsDocuments: Bool?
  public var showsMemory = false
  public var meetingMode: String?
  public var meetingPeriod: String?
  public init(recordingID: String? = nil) { self.meetingID = recordingID }
}

struct RecordContent {
  var projects: [WorkspaceProject] = []
  var render: (@MainActor (WorkspaceDestination) -> AnyView)?
}

extension EnvironmentValues {
  @Entry var recordContent = RecordContent()
  @Entry public var workspaceNavigation: WorkspaceNavigation? = nil
}

extension Model {
  func revealProjectSources() {
    let visit = materialNavigation
    // The switcher can show sources on either project route. Treat it as
    // authoritative after the first switch and keep the search in this visit.
    let ownProject = material == .project(uid) || material == .projectSources(uid)
    let sourcesVisible = visit.showsDocuments ?? (material == .projectSources(uid))
    if ownProject, sourcesVisible, !visit.showsMemory, visit.meetingID == nil {
      visit.documentID = nil
      visit.localSourceID = nil
    } else {
      browse(.projectSources(uid))
    }
  }

  func browse(_ target: WorkspaceDestination, recordingID: String? = nil) {
    runReturn = nil
    if case .preferences(let page) = target {
      preference = page
      settings = true
      return
    }
    expanded = false
    inbox = false
    search = false
    settings = false
    materialNavigation = WorkspaceNavigation(recordingID: recordingID)
    if material == target { materialRevision += 1 }
    material = target
  }
}

/// Records use the same sidebar. Going back restores the original thread and inspector.
struct Materials: View {
  @Environment(\.recordContent) private var records
  @Environment(Model.self) private var m
  @Environment(Library.self) private var library
  let target: WorkspaceDestination
  let nav: Bool
  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        if !nav {
          Spacer().frame(width: 77)
          Icon("sidebar.left", "Показать меню") { m.side = true }
        }
        Button { m.material = nil } label: {
          GlyphLabel("К чату", systemImage: "arrow.left").padding(7).hover()
        }
        Spacer()
        switch target {
        case .meetings, .unassigned:
          scope("Все встречи", .meetings)
          scope("Без проекта", .unassigned)
        case .sources:
          Text("Источники всех проектов").foregroundStyle(UI.muted)
        case .memory(let id):
          scope("Встречи проекта", .project(id))
          scope("Источники проекта", .projectSources(id))
        case .project, .projectSources:
          scope("Все встречи", .meetings)
          scope("Все источники", .sources)
          Popup("Добавить материал") {
            GlyphLabel("Добавить", systemImage: "plus").padding(7).hover()
          } items: {
            OptionRow("waveform", "Добавить встречу") { m.meetingForm = true }
            OptionRow("folder", "Добавить папку") {
              m.choose(index: true, folder: true, revealSources: true)
            }
            OptionRow("doc", "Добавить файлы") {
              m.choose(index: true, revealSources: true)
            }
          }
        default: EmptyView()
        }
      }.font(.system(size: 13)).bar()
      records.render?(target)
        .environment(\.workspaceNavigation, m.materialNavigation)
        .environment(\.workspaceMaterials, rows)
        .environment(\.workspaceSourceActions, SourceActions(library: library, projectID: ownerID))
        .environment(\.workspaceImport, importAction)
        .id(target).id(m.materialRevision).frame(maxWidth: .infinity, maxHeight: .infinity)
        .buttonStyle(.automatic)
    }
  }
  private var importAction: ProjectImportAction? {
    guard let ownerID, ownerID == m.uid else { return nil }
    return ProjectImportAction { urls in
      guard ownerID == m.uid else { return }
      m.receive(urls, index: true)
    }
  }
  private var ownerID: UUID? {
    switch target {
    case .project(let id), .projectSources(let id), .memory(let id): return id
    default: return nil
    }
  }
  private var rows: [WorkspaceMaterial] {
    if let ownerID { return library.materials(includeFiles: true, ownerID: ownerID) }
    guard target == .meetings || target == .sources else { return [] }
    return library.materials(includeFiles: target == .sources)
  }
  private func scope(_ name: String, _ value: WorkspaceDestination) -> some View {
    Button { m.browse(value) } label: {
      Text(name).padding(.horizontal, 10).frame(height: 28).hover(value == target)
    }.accessibilityAddTraits(value == target ? .isSelected : [])
  }
}

/// Folder controls belong to the project's source list, never to meetings or settings.
public struct WorkspaceFolders: View {
  @Environment(Model.self) private var model
  public init() {}
  public var body: some View {
    if !model.folders.isEmpty {
      Group {
        if model.folders.count == 1 {
          FolderRows()
        } else {
          ScrollView { VStack(spacing: 6) { FolderRows() } }.frame(maxHeight: 132)
        }
      }.padding(.horizontal, 56).buttonStyle(.plain)
    }
  }
}

struct MaterialScope: View {
  @Environment(\.recordContent) private var records
  @Environment(Model.self) private var m
  var meetings: Bool
  var body: some View {
    if records.render != nil {
      HStack(spacing: 4) {
        Text("В проекте").padding(.horizontal, 10).frame(height: 28)
          .background(UI.selected, in: RoundedRectangle(cornerRadius: 9))
        Button(meetings ? "Все встречи" : "Все источники") { m.browse(meetings ? .meetings : .sources) }
          .padding(.horizontal, 9).frame(height: 28).hover()
        if meetings {
          Button("Без проекта") { m.browse(.unassigned) }.padding(.horizontal, 9).frame(height: 28).hover()
        }
      }.font(.system(size: 13))
    }
  }
}

/// Only metadata and a local open action cross the view boundary. The original
/// content keeps its project, search rules, and store.
public struct WorkspaceMaterial: Identifiable {
  public struct ID: Hashable {
    let owner: UUID
    let item: Attachment
  }
  public let id: ID
  public let name: String
  public let project: String
  public var isMeeting: Bool { id.item.kind == .meeting }
  public let date: Date?
  let note: String?
  let matches: (String) -> Bool
  let excerpt: (String) -> SourceExcerpt?
  let open: @MainActor (String) -> Void
  @MainActor func show(matching phrase: String = "") { open(phrase) }
  public func includes(_ query: String, after cutoff: Date?) -> Bool {
    if let cutoff, date.map({ $0 >= cutoff }) != true { return false }
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return q.isEmpty || name.localizedCaseInsensitiveContains(q) || project.localizedCaseInsensitiveContains(q) || matches(q)
  }
}

extension EnvironmentValues {
  @Entry public var workspaceMaterials: [WorkspaceMaterial] = []
}

extension Library {
  /// Open the existing project by UUID. Names may coincide across stores.
  func activate(_ project: WorkspaceProject) {
    if let index = projects.firstIndex(where: { $0.uid == project.id }) {
      move(index)
    } else {
      let item = Model.empty(name: project.name, id: project.id)
      wire(item)
      projects.append(item)
      move(projects.count - 1)
    }
    m.link(project)
    m.show(m.current)
  }

  func materials(includeFiles: Bool, ownerID: UUID? = nil) -> [WorkspaceMaterial] {
    var result: [WorkspaceMaterial] = []
    for owner in projects where ownerID == nil || ownerID == owner.uid {
      func append(_ attachment: Attachment, date: Date? = nil, text: String, note: String? = nil) {
        result.append(WorkspaceMaterial(id: .init(owner: owner.uid, item: attachment), name: attachment.name,
          project: owner.name, date: date, note: note,
          matches: { SourceExcerpt.range(of: $0, in: text) != nil },
          excerpt: { SourceExcerpt(text, matching: $0) }, open: { [weak self, weak owner] query in
            guard let self, let owner else { return }
            var target = attachment
            if !query.isEmpty {
              if attachment.url != nil || attachment.meetingID != nil {
                target.segmentKey = SourceExcerpt.passage(text, matching: query)
              } else if owner.demo {
                target = Sample.source(attachment.kind, query)
              }
            }
            self.visit(owner) { owner.view(target) }
          }))
      }
      for minute in owner.meetings { append(Attachment(minute), date: minute.date, text: minute.text) }
      if includeFiles {
        for doc in owner.docs {
          let note = doc.status != "В индексе" ? doc.status :
            (doc.managed == true ? doc.url.deletingLastPathComponent().lastPathComponent : nil)
          append(Attachment(doc), date: doc.modified, text: doc.text, note: note)
        }
      }
      if owner.demo {
        for sample in includeFiles ? [Detail.meeting, .doc] : [.meeting] {
          append(Attachment(sample), text: Sample.content(sample))
        }
      }
    }
    return result.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
  }
}

public struct WorkspaceMaterialRow: View {
  @Environment(\.workspaceNavigation) private var navigation
  let item: WorkspaceMaterial
  let phrase: String
  public init(_ item: WorkspaceMaterial, matching phrase: String = "") {
    self.item = item
    self.phrase = phrase
  }
  public var body: some View {
    let detail = [item.project, item.id.item.label, item.note].compactMap { $0 }.joined(separator: " · ")
    WorkspaceSourceRow(item.name, icon: item.id.item.kind.icon, subtitle: detail, date: item.date,
                       excerpt: item.excerpt(phrase)) {
      if let navigation, item.id.item.url != nil {
        navigation.localSourceID = item.id
      } else {
        item.show(matching: phrase)
      }
    }
  }
}
