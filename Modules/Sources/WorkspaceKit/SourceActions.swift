import SwiftUI

enum SourceAction {
  case recording(String)
  case document(WorkspaceDocument)
  case localFile(WorkspaceMaterial.ID)
  case actionPoint(recording: String, id: UUID, title: String, assignee: String?)

  @MainActor func source(in project: Model) -> Attachment? {
    switch self {
    case .recording(let key), .actionPoint(let key, _, _, _):
      guard let entry = project.recordings.first(where: { $0.id == key }) else { return nil }
      return Attachment(entry)
    case .localFile(let id):
      guard let file = id.file(in: project), !file.text.isEmpty else { return nil }
      return Attachment(file)
    case .document(let doc):
      guard project.availableDocuments.contains(doc) else { return nil }
      return Attachment(doc)
    }
  }
}

/// Resolve the project at click time too. A visible menu may outlive a move,
/// a document update, or a project being archived.
@MainActor struct SourceActions {
  let library: Library
  let projectID: UUID?

  func destinations(for action: SourceAction) -> [Model] {
    library.projects.filter { owner in
      owner.linked && (projectID == nil || owner.uid == projectID) && action.source(in: owner) != nil
    }
  }

  func run(_ action: SourceAction, project id: UUID) {
    guard let project = destinations(for: action).first(where: { $0.uid == id }),
          let reference = action.source(in: project) else {
      library.m.warning = "Источник изменился или больше не доступен в этом проекте."
      return
    }
    library.visit(project) {
      switch action {
      case .document, .recording, .localFile:
        project.material = nil
        if project.responding != nil || project.threads[project.current].alertText != nil { project.newChat() }
        if project.replyMode == .direct { project.replyMode = .local }
        project.attach(reference)
      case .actionPoint(_, let origin, let title, let person):
        let name = person?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        let draft = TaskDraft(title: title.clean, assignee: name.isEmpty ? "Без исполнителя" : String(name.prefix(80)))
        project.propose("", [reference], origin: origin, suggestion: draft)
      }
    }
  }
}

/// The embedded views also run in isolation in the test host. A discussion
/// button is only meaningful if the user has a project and an available source.
public struct WorkspaceSourceButton: View {
  @Environment(\.workspaceSourceActions) private var actions
  private let action: SourceAction
  public init(document: WorkspaceDocument) { action = .document(document) }
  init(localFile: WorkspaceMaterial.ID) { action = .localFile(localFile) }
  public init(recordingID: String) { action = .recording(recordingID) }
  public init(recordingID: String, pointID: UUID, title: String, assignee: String?) {
    action = .actionPoint(recording: recordingID, id: pointID, title: title, assignee: assignee)
  }

  private func label(_ project: Model?) -> String {
    if case .actionPoint(_, let origin, _, _) = action {
      if let task = project?.taskFrom(origin) { return "Открыть " + task.code }
      return "Создать задачу"
    }
    return "Обсудить в чате"
  }
  public var body: some View {
    if let actions {
      let projects = actions.destinations(for: action)
      if projects.count == 1, let project = projects.first {
        Button(label(project)) { actions.run(action, project: project.uid) }
          .help("Проект «\(actions.library.projectLabel(project))»")
      } else if !projects.isEmpty {
        Popup(label(nil), width: 268) {
          HStack(spacing: 6) { Text(label(nil)); Glyph("chevron.down", 10) }
        } items: {
          MenuTitle("Выбери проект")
          ForEach(projects, id: \.uid) { project in
            OptionRow("folder", actions.library.projectLabel(project)) { actions.run(action, project: project.uid) }
          }
        }
      }
    }
  }
}
