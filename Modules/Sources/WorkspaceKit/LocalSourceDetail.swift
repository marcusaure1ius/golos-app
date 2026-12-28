import SwiftUI

extension WorkspaceMaterial.ID {
  @MainActor func file(in project: Model) -> LocalDoc? {
    guard owner == project.uid else { return nil }
    return project.docs.first { item.refers(to: $0) }
  }
}

/// Keep the source list, project scope and query intact. The visit holds an
/// identity, not a stale copy of a file that may have changed during a scan.
public struct WorkspaceLocalSourceDetail: View {
  @Environment(Library.self) private var library
  @Environment(\.workspaceMaterials) private var materials
  let id: WorkspaceMaterial.ID
  let phrase: String
  let back: () -> Void

  public init(id: WorkspaceMaterial.ID, matching phrase: String, back: @escaping () -> Void) {
    self.id = id
    self.phrase = phrase
    self.back = back
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Button(action: back) {
        GlyphLabel("Источники", systemImage: "chevron.left").padding(.vertical, 3).contentShape(Rectangle())
      }.buttonStyle(.plain).foregroundStyle(UI.blue).accessibilityLabel(phrase.isEmpty ? "К списку документов" : "К результатам поиска")
      if let item = materials.first(where: { $0.id == id }),
         let owner = library.projects.first(where: { $0.uid == id.owner }),
         let file = id.file(in: owner) {
        Text(verbatim: item.name).font(.system(size: 26, weight: .semibold))
          .lineLimit(2).truncationMode(.middle).help(item.name)
        Text(verbatim: [library.projectLabel(owner), item.id.item.label, item.note]
          .compactMap { $0 }.joined(separator: " · "))
          .font(.system(size: 13)).foregroundStyle(UI.muted).lineLimit(2)
        HStack(spacing: 8) {
          WorkspaceSourceButton(localFile: id).buttonStyle(Pill(primary: true))
          Button("Показать в Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([file.url])
          }.buttonStyle(Pill())
          Popup("Действия с файлом", width: 241) {
            Glyph("ellipsis", 16).frame(width: 30, height: 30).hover()
          } items: {
            OptionRow("arrow.clockwise", "Обновить индекс") {
              guard id.file(in: owner) != nil else { return }
              owner.receive([file.url], index: true)
            }.disabled(owner.importing)
            OptionRow("minus.circle", "Исключить из индекса") {
              guard id.file(in: owner) != nil else { return }
              owner.exclude(file.url)
              back()
            }.disabled(owner.importing)
          }.buttonStyle(.plain)
        }
        Rule()
        if file.text.isEmpty {
          Text(file.status).foregroundStyle(UI.muted)
          Spacer()
        } else {
          ScrollViewReader { scroll in
            ScrollView {
              LocalPassageViewer(text: file.text, key: nil, scroll: scroll, phrase: phrase)
                .font(.system(size: 14)).padding(.trailing, 12).padding(.vertical, 8)
            }
          }.id(id)
        }
      } else {
        ContentUnavailableView("Файл изменился или удалён", systemImage: "doc",
          description: Text("Вернись к списку источников, чтобы увидеть актуальные результаты."))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .padding(.horizontal, 56).padding(.top, 24).padding(.bottom, 20)
  }
}
