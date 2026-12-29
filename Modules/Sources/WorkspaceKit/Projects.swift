import SwiftUI

extension Model {
  var unread: Int { letters.filter { !$0.read && !$0.dismissed }.count }
  func options(_ c: Conversation) -> some View {
    Group {
      OptionRow("pin", c.pinned ? "Открепить" : "Закрепить") { self.threads[c.id].pinned.toggle() }
      OptionRow("pencil", "Переименовать") {
        self.newName = c.title
        self.rename = c.id
      }
      OptionRow("doc.on.doc", "Скопировать переписку") {
        self.copy(
          ([c.question, c.answer] + c.messages.flatMap { [$0.question, $0.answer] }).joined(
            separator: "\n\n"))
      }
      Rule().padding(.vertical, 5)
      OptionRow("square.and.pencil", "Новый чат", "⌘N") { self.newChat() }
      OptionRow("checklist", "Новая задача", "⇧⌘N") { self.newTask() }
      OptionRow("magnifyingglass", "Поиск по проекту", "⌘K") { self.search = true }
      Rule().padding(.vertical, 5)
      OptionRow("trash", "Удалить чат") { self.removal = .chat(c.id) }.foregroundStyle(UI.danger)
    }
  }
}
struct ProjectRow: View {
  @Environment(\.recordContent) private var records
  @Environment(Library.self) var library
  @Environment(Model.self) var m
  @State var hover = false
  let index: Int
  let project: Model
  var body: some View {
    let p = project
    let active = p === m
    let linked = p.linked
    VStack(spacing: 1) {
      HStack(spacing: 1) {
        Button {
          if active && m.material != nil { m.material = nil }
          else if active {
            withAnimation(.easeOut(duration: 0.16)) { p.project.toggle() }
          } else {
            library.move(index)
          }
        } label: {
          HStack(spacing: 8) {
            Glyph(active && p.project ? "folder.fill" : "folder", 16)
            Text(library.projectLabel(p)).fontWeight(active ? .medium : .regular).lineLimit(1).truncationMode(.middle)
            if p.demo { Text("Пример").font(.system(size: 11)).foregroundStyle(UI.muted) }
            Spacer(minLength: 0)
          }.padding(.leading, 8).frame(height: 31).contentShape(Rectangle())
        }
        if active || hover {
          Popup("Меню проекта") {
            Glyph("ellipsis").frame(width: 24, height: 26)
          } items: {
            if linked {
              OptionRow("waveform", "Встречи проекта") {
                library.move(index)
                p.browse(.project(p.uid))
              }
              if p.knowledge?.memory != nil {
                OptionRow("text.book.closed", "Память проекта") {
                  library.move(index)
                  p.browse(.memory(p.uid))
                }
              }
            }
            if !p.demo {
              OptionRow("arrow.triangle.2.circlepath", "Constance") {
                library.move(index)
                p.openConstance()
              }
              OptionRow("automation", "Автоматизации") {
                library.move(index)
                p.selectedRun = nil
                p.browse(.preferences(.automations))
              }
              OptionRow("list.bullet", p.briefMenuTitle) {
                library.startProjectBrief(in: p)
              }
            }
            OptionRow("pencil", "Переименовать проект") {
              library.editing = p
              library.creating = true
            }
            OptionRow("books.vertical", "Источники проекта") {
              library.move(index)
              p.open(.files)
            }
            Rule().padding(.vertical, 5)
            OptionRow("archivebox", "В архив") { library.archive(p) }
            OptionRow("trash", "Удалить проект") { m.removal = .project(p) }.foregroundStyle(UI.danger)
          }
          Icon("square.and.pencil", "Новый чат в проекте", 14) {
            library.move(index)
            p.newChat()
          }
          Icon("plus", "Новая задача в проекте", 14) {
            library.move(index)
            p.newTask()
          }
        }
      }.padding(.trailing, 3).hover(hover).liveHover { hover = $0 }
        .contextMenu {
          Button("Переименовать проект") {
            library.editing = p
            library.creating = true
          }
          Button("В архив") { library.archive(p) }
          Button("Удалить проект", role: .destructive) { m.removal = .project(p) }
          Button {
            library.move(index)
            p.newChat()
          } label: {
            Label("Новый чат", systemImage: "square.and.pencil")
          }
          Button {
            library.move(index)
            p.newTask()
          } label: {
            Label("Новая задача", systemImage: "plus")
          }
          Button {
            library.move(index)
            p.open(.files)
          } label: {
            Label("Источники", systemImage: "books.vertical")
          }
          if linked, p.knowledge?.memory != nil {
            Button {
              library.move(index)
              p.browse(.memory(p.uid))
            } label: {
              Label("Память проекта", systemImage: "text.book.closed")
            }
          }
        }
      if active && p.project {
        ForEach(
          p.threads.sorted { a, b in
            a.pinned != b.pinned ? a.pinned : (a.id < 4 && b.id < 4 ? a.id < b.id : a.id > b.id)
          }
        ) { c in
          let selected = c.id == p.current && !m.inbox && m.material == nil
          HStack(spacing: 0) {
            Button {
              m.show(c.id)
            } label: {
              HStack(spacing: 5) {
                if c.pinned { Glyph("pin", 12) }
                Text(c.title).lineLimit(1)
                Spacer(minLength: 0)
              }.padding(.leading, 32).frame(height: 31).contentShape(Rectangle())
            }
            if selected {
              Popup("Действия с чатом") {
                Glyph("ellipsis").frame(width: 26, height: 26)
              } items: {
                m.options(c)
              }
            }
          }.padding(.trailing, 5).hover(selected, 9).contextMenu {
            Button("Переименовать") {
              m.newName = c.title
              m.rename = c.id
            }
            Button(c.pinned ? "Открепить" : "Закрепить") { m.threads[c.id].pinned.toggle() }
            Button("Удалить чат", role: .destructive) { m.removal = .chat(c.id) }
            Button("Скопировать название") { m.copy(c.title) }
          }.help(c.title)
        }
      }
    }
  }
}
extension Library {
  var unread: Int {
    let notices = projects.reduce(0) { $0 + $1.unread }
    return notices + inboxEntries.filter {
      !inboxSettings.read.contains($0.id) && !inboxSettings.archived.contains($0.id)
    }.count
  }
  func visit(_ owner: Model, perform: () -> Void) {
    guard let index = projects.firstIndex(where: { $0 === owner }) else { return }
    if owner !== m { move(index, preservingScope: true) }
    owner.inbox = false
    perform()
  }
}
struct Inbox: View {
  @Environment(Library.self) var library
  @Environment(Model.self) var m
  let nav: Bool
  @State var archived = false
  @State var deferred = false
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        if !nav {
          Spacer().frame(width: 77)
          Icon("sidebar.left", "Показать меню") { m.sidebar() }
        }
        Icon("chevron.left", "Вернуться в чат") { m.inbox = false }
        Text("Входящие").fontWeight(.medium).fixedSize()
        Spacer(minLength: 0)
        ViewThatFits(in: .horizontal) {
          HStack {
            if !archived, library.unread > 0 {
              Button("Прочитать все") { library.readAll() }.padding(7).hover()
            }
            Button(archived ? "Входящие" : "Архив") { deferred = false; archived.toggle() }.padding(7).hover()
          }.fixedSize()
          HStack(spacing: 4) {
            if !archived, library.unread > 0 {
              Icon("checkmark.circle", "Прочитать все") { library.readAll() }
            }
            Icon(archived ? "tray" : "archivebox", archived ? "Входящие" : "Архив") {
              deferred = false
              archived.toggle()
            }
          }
        }
        Icon("sidebar.right", m.right ? "Скрыть панель" : "Показать панель") { m.toggleRight() }
      }.bar()
      ScrollViewReader { proxy in
        entries.task {
          guard let target = library.inboxFocus else { return }
          archived = library.inboxSettings.archived.contains(target)
          deferred = false
          await Task.yield()
          guard !Task.isCancelled, library.inboxFocus == target else { return }
          proxy.scrollTo(target, anchor: .center)
          library.inboxFocus = nil
        }
      }
    }
  }

  private var entries: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Text("Все проекты").font(.system(size: 13)).foregroundStyle(UI.muted)
        let waiting = library.allInboxEntries.filter { (library.inboxSettings.snoozed?[$0.id] ?? .distantPast) > library.inboxTime }
        InboxHeading(archived: archived, deferred: $deferred, count: waiting.count)
        let rows = deferred ? waiting : library.inboxEntries.filter { library.inboxSettings.archived.contains($0.id) == archived }
        if rows.isEmpty && deferred {
          Text("Нет отложенных предложений.").foregroundStyle(UI.muted)
        } else if rows.isEmpty && !library.projects.contains(where: { project in project.letters.contains { $0.dismissed == archived } }) {
          Text(archived ? "Архив пуст" : "Новых сообщений нет.").foregroundStyle(UI.muted)
          if !archived {
            Button("Настроить уведомления") { m.browse(.preferences(.notifications)) }
              .foregroundStyle(UI.blue).padding(.horizontal, 6).padding(.vertical, 4).hover().padding(.leading, -6)
          }
        }
        ForEach(rows) { entry in
          Rule()
          InboxRow(entry: entry, archived: archived, deferred: deferred).id(entry.id)
        }
        if !deferred {
          ForEach(library.projects, id: \.uid) { project in messages(project) }
        }
      }.frame(maxWidth: 736, alignment: .leading).padding(25).frame(maxWidth: .infinity)
    }
  }
  private func messages(_ m: Model) -> some View {
          ForEach(m.letters.indices, id: \.self) { i in
            let n = m.letters[i]
            if n.dismissed == archived {
              Rule()
              GlyphLabel(m.name, systemImage: "folder").foregroundStyle(UI.muted)
              HStack {
                if !n.read { Circle().fill(.blue).frame(width: 7, height: 7) }
                Text(n.title).font(.system(size: 16, weight: .semibold))
                Spacer()
                Icon(
                  n.read ? "envelope" : "envelope.open",
                  n.read ? "Отметить непрочитанным" : "Отметить прочитанным"
                ) { m.letters[i].read.toggle() }
                Icon(archived ? "tray" : "archivebox", archived ? "Вернуть во входящие" : "В архив")
                { m.letters[i].dismissed.toggle() }
              }
              Text(n.text).font(.system(size: 15)).lineSpacing(5).textSelection(.enabled)
              HStack(spacing: 16) {
                if i == 0 {
                  Button("Встреча 32:14") {
                    m.letters[i].read = true
                    library.visit(m) { m.view(.talk("32:14")) }
                  }.foregroundStyle(UI.blue)
                } else if let idx = m.work.firstIndex(where: { $0.id == (i == 1 ? 25 : 24) }) {
                  Button("Задача " + m.work[idx].code) {
                    m.letters[i].read = true
                    library.visit(m) { m.select(idx) }
                  }.foregroundStyle(UI.blue)
                }
                Button("Обсудить") { library.visit(m) { m.discuss(i) } }.foregroundStyle(UI.blue)
              }
            }
          }
  }
}
