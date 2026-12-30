import SwiftUI

extension String { var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
extension EnvironmentValues {
  @Entry var workspaceBrand: NSImage? = nil
}

struct BrandMark: View {
  @Environment(\.workspaceBrand) private var brand
  static let image = Bundle.main.url(forResource: "Brand", withExtension: "png").flatMap(
    NSImage.init(contentsOf:))
  var body: some View {
    if let mark = brand ?? Self.image {
      Image(nsImage: mark).resizable().frame(width: 28, height: 28).accessibilityHidden(true)
    }
  }
}
struct Pill: ButtonStyle {
  @Environment(\.isEnabled) var enabled
  var primary = false
  var danger = false
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 13.5, weight: .medium)).padding(
      .horizontal, primary ? 16 : 12
    ).frame(minHeight: primary ? 36 : 30).foregroundStyle(
      (danger || primary) ? UI.paper : Color.primary
    ).background(danger ? UI.danger : primary ? Color.primary : UI.selected, in: Capsule()).hover(
      false, 18
    ).opacity(enabled ? configuration.isPressed ? 0.65 : 1 : primary ? 0.56 : 0.36)
  }
}
extension View {
  func entry(_ focus: Bool = false) -> some View {
    // AppKit can report 17 or 18 pt for the same single line during layout.
    // Keep the conversation anchored as the draft settles. Multiline fields grow.
    self.textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(.primary)
      .padding(.horizontal, 11).padding(.vertical, 10).frame(minHeight: 38).background(
      UI.paper, in: RoundedRectangle(cornerRadius: 11)
    ).overlay(RoundedRectangle(cornerRadius: 11).stroke(focus ? UI.blue : UI.line, lineWidth: 1))
  }
  func quickAction() -> some View {
    self.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).frame(height: 34)
      .hover().padding(.horizontal, -9)
  }
}
struct FormCard<Content: View>: View {
  let title: String
  var cancel: () -> Void
  @ViewBuilder var content: () -> Content
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(title).font(.system(size: 19, weight: .medium))
        Spacer()
        Button {
          cancel()
        } label: {
          Glyph("xmark", 13).frame(width: 26, height: 26).hover()
        }.accessibilityLabel("Закрыть").keyboardShortcut(.cancelAction)
      }
      content()
    }.textFieldStyle(.plain).padding(18).frame(width: 512).background(
      UI.paper, in: RoundedRectangle(cornerRadius: 17)
    ).overlay(RoundedRectangle(cornerRadius: 17).stroke(UI.line)).compositingGroup().shadow(
      color: .black.opacity(0.12), radius: 20, y: 7
    ).buttonStyle(Press())
  }
}
struct ProjectForm: View {
  @Environment(Library.self) var library
  @State var name = ""
  @State var note = ""
  @State var folders = [URL]()
  @FocusState var focus: Bool
  func add(_ urls: [URL]) {
    for u in urls
    where !folders.contains(u)
      && (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    { folders.append(u) }
  }
  var body: some View {
    let taken = library.conflict(name.clean, except: library.editing)
    let tooLong = name.clean.count > 200
    let editing = library.editing
    FormCard(
      title: editing == nil ? "Создать проект" : "Изменить проект",
      cancel: { library.creating = false }
    ) {
      VStack(alignment: .leading, spacing: 9) {
        Text("Название проекта").fontWeight(.medium)
        HStack(spacing: 0) {
          Glyph("folder", 16).frame(width: 40, height: 40).background(UI.faint)
          Border().frame(height: 40)
          // Keep the 14 pt placeholder on the editor baseline as focus moves.
          TextField("Например, запуск продукта", text: $name).focused($focus).frame(minHeight: 17).padding(
            .horizontal, 10
          ).accessibilityLabel("Название проекта")
        }.clipShape(RoundedRectangle(cornerRadius: 12)).overlay(
          RoundedRectangle(cornerRadius: 12).stroke(focus ? UI.blue : UI.line))
        if taken { Text("Проект с таким названием уже есть. Проверь также архив.").foregroundStyle(UI.danger) }
        if tooLong { Text("В названии может быть до 200 символов.").foregroundStyle(UI.danger) }
        TextField("Описание проекта (необязательно)", text: $note, axis: .vertical).lineLimit(1...3)
          .entry()
      }
      if editing == nil {
        Text("Исходные папки").fontWeight(.medium)
        VStack(spacing: 10) {
          if !folders.isEmpty {
            ScrollView {
              ForEach(folders, id: \.self) { u in
                HStack {
                  Text(u.path).truncationMode(.middle).lineLimit(1)
                  Spacer()
                  Button("Убрать") { folders.removeAll { $0 == u } }
                }
              }
            }.frame(height: min(88, CGFloat(folders.count) * 25))
          }
          Text("Папки на этом Mac будут обновляться автоматически").foregroundStyle(UI.muted).font(
            .system(size: 13))
          Button {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = true
            panel.prompt = "Добавить"
            panel.begin { if $0 == .OK { add(panel.urls) } }
          } label: {
            GlyphLabel("Добавить папку", systemImage: "folder.badge.plus")
          }.buttonStyle(Pill())
        }.frame(maxWidth: .infinity).padding(.vertical, 18).padding(.horizontal, 12).overlay(
          RoundedRectangle(cornerRadius: 12).stroke(UI.line)
        ).dropDestination(for: URL.self) { urls, _ in
          add(urls)
          return true
        }
      }
      HStack {
        Spacer()
        Button(editing == nil ? "Создать проект" : "Сохранить") {
          Task {
            guard let owner = await library.saveProject(name, note) else { return }
            if editing == nil && !folders.isEmpty {
              owner.connect(folders)
              owner.open(.files)
            }
          }
        }.buttonStyle(Pill(primary: true)).disabled(name.clean.isEmpty || taken || tooLong || library.blocked)
          .keyboardShortcut(.defaultAction)
      }
    }.disabled(library.busy).onAppear {
      name = editing?.localName ?? editing?.name ?? ""
      note = editing?.about ?? ""
    }.task {
      do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
      focus = true
    }
  }
}
extension Model {
  var modal: Bool { rename != nil || removal != nil || dateEditor != nil || assigneeEditor != nil || meetingForm || memoryNote != nil }
  func dismissModal() {
    guard memoryNote?.saving != true else { return }
    memoryNote = nil
    rename = nil
    removal = nil
    dateEditor = nil
    assigneeEditor = nil
    meetingForm = false
  }
}
struct Dialogs: View {
  @Environment(Library.self) var library
  @Environment(Model.self) var m
  @Environment(Layers.self) var layers
  @State var date = Date()
  var body: some View {
    @Bindable var m = m
    ZStack {
      if library.creating || m.modal {
        Color.black.opacity(0.12).onTapGesture {
          guard !library.busy else { return }
          library.creating = false
          m.dismissModal()
        }.onAppear {
          layers.dismiss()
          library.window?.makeFirstResponder(nil)
        }
        if library.creating {
          ProjectForm()
        } else if let note = m.memoryNote {
          MemoryNoteForm(note: note).id(note.id)
        } else if m.meetingForm {
          TranscriptForm()
        } else if let i = m.rename {
          FormCard(title: "Переименовать чат", cancel: { m.rename = nil }) {
            TextField("Название чата", text: $m.newName).entry()
            HStack {
              Spacer()
              Button("Сохранить") {
                m.threads[i].title = m.newName.clean
                m.rename = nil
              }.buttonStyle(Pill(primary: true)).disabled(m.newName.clean.isEmpty).keyboardShortcut(
                .defaultAction)
            }
          }
        } else if let target = m.assigneeEditor {
          AssigneeForm(target: target)
        } else if let target = m.dateEditor {
          FormCard(title: "Срок задачи", cancel: { m.dateEditor = nil }) {
            MonthPicker(date: $date, currentDay: library.today)
            Rule()
            HStack {
              Button("Без срока") {
                m.setDue(TaskDeadline.none, for: target)
                m.dateEditor = nil
              }.padding(7).hover()
              Spacer()
              Text(TaskDeadline.string(date)).foregroundStyle(UI.muted)
              Button("Применить") {
                m.setDue(TaskDeadline.string(date), for: target)
                m.dateEditor = nil
              }.buttonStyle(Pill(primary: true))
            }
          }.onAppear { date = TaskDeadline.date(m.due(for: target), now: library.today) ?? library.today }
        } else if let choice = m.removal {
          confirmation(choice)
        }
      }
    }.animation(.easeOut(duration: 0.14), value: library.creating || m.modal)
  }
  func confirmation(_ r: Removal) -> some View {
    let title: String
    let details: String
    switch r {
    case .project(let p):
      title = "Удалить проект?"
      details =
        "Чаты, задачи и локальные материалы проекта «\(library.projectLabel(p))» будут удалены. Исходные файлы на диске останутся. Чтобы сохранить данные, выбери «В архив»."
    case .chat(let i):
      title = "Удалить чат?"
      details =
        "История «\(m.threads[i].title)» будет удалена. Задачи и источники проекта сохранятся."
    case .task(let id):
      title = "Удалить задачу?"
      details = (m.work.first { $0.id == id }?.name ?? "") + " · Подзадачи тоже будут удалены."
    }
    return FormCard(title: title, cancel: { m.removal = nil }) {
      Text(details).lineSpacing(4).foregroundStyle(UI.muted)
      HStack {
        Spacer()
        Button("Отмена") { m.removal = nil }.buttonStyle(Pill())
        Button("Удалить") {
          m.removal = nil
          switch r {
          case .project(let p): Task { await library.deleteProject(p) }
          case .chat(let i): m.eraseChat(i)
          case .task(let id): m.eraseTask(id)
          }
        }.buttonStyle(Pill(primary: true, danger: true))
      }
    }
  }
}
