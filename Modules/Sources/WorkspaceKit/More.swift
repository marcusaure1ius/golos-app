import SwiftUI
import DictationKit

struct TaskList: View {
  let width: CGFloat
  @Environment(Model.self) var m
  @State private var columns: [Stage: CGRect] = [:]
  @GestureState private var drag: BoardDrag?
  private struct BoardDrag {
    let id: Int
    let point: CGPoint
    let translation: CGSize
  }
  private func destination(_ point: CGPoint) -> Stage? {
    columns.first(where: { $0.value.contains(point) })?.key
  }
  private var target: Stage? { drag.flatMap { destination($0.point) } }
  private func transfer(_ id: Int) -> some Gesture {
    DragGesture(minimumDistance: 5, coordinateSpace: .named("board"))
      .updating($drag) { value, state, _ in
        state = BoardDrag(id: id, point: value.location, translation: value.translation)
      }
      .onEnded { value in
        let stage = destination(value.location)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { m.moveTask(id, to: stage) }
      }
  }
  @State var folded = Set<Int>()
  var body: some View {
    @Bindable var m = m
    VStack(alignment: .leading, spacing: 17) {
      GlyphLabel(m.name, systemImage: "folder").foregroundStyle(UI.muted)
      HStack {
        Text("Задачи").font(.system(size: 23, weight: .semibold))
        Spacer()
        if !m.demo && m.constance == nil {
          Icon("arrow.triangle.2.circlepath", "Подключить Constance") {
            m.openConstance()
          }
        }
        Icon("list.bullet", "Список") { m.board = false }.hover(!m.board)
        Icon("rectangle.split.3x1", "Доска") {
          m.board = true
          if width < 690 { m.expanded = true }
        }.hover(m.board)
        if !m.adding {
          Button { m.newTask() } label: {
            ViewThatFits(in: .horizontal) {
              GlyphLabel("Новая задача", systemImage: "plus").fixedSize()
              Glyph("plus", 15)
            }.accessibilityLabel("Новая задача")
          }.buttonStyle(Pill())
        }
      }
      if !m.demo, let board = m.constance {
        ConstanceStatus(board: board)
      }
      if m.adding { NewTaskForm() }
      if m.work.isEmpty && !m.adding {
        Text("В проекте пока нет задач.").foregroundStyle(UI.muted)
      }
      if m.board {
        ScrollView(.horizontal) {
          HStack(alignment: .top, spacing: 12) {
            ForEach(Stage.allCases, id: \.self) { s in
              VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                  Label(s.rawValue, systemImage: s.icon).fontWeight(.medium)
                  Spacer(minLength: 3)
                  Text(String(m.work.filter { $0.stage == s }.count)).monospacedDigit()
                    .foregroundStyle(UI.muted).font(.system(size: 13))
                }.padding(.horizontal, 3).padding(.vertical, 5).accessibilityElement(children: .combine)
                ForEach(m.work.indices, id: \.self) { i in
                  if m.work[i].stage == s {
                    item(i).padding(10).background(UI.paper, in: RoundedRectangle(cornerRadius: 7))
                      .contentShape(Rectangle())
                      .shadow(
                        color: .black.opacity(drag?.id == m.work[i].id ? 0.12 : 0), radius: 8, y: 3
                      )
                      .offset(drag?.id == m.work[i].id ? (drag?.translation ?? .zero) : .zero)
                      .zIndex(drag?.id == m.work[i].id ? 2 : 0)
                      .highPriorityGesture(transfer(m.work[i].id))
                  }
                }
                Spacer(minLength: 22)
              }.padding(8).frame(width: min(365, max(151, (width - 88) / 3))).background {
                let outline = RoundedRectangle(cornerRadius: 10)
                outline.fill(UI.faint).overlay {
                  outline.strokeBorder(UI.blue, lineWidth: 1.5)
                    .opacity(target == s ? 1 : 0)
                    .animation(.easeOut(duration: 0.12), value: target == s)
                }
              }
              .zIndex(m.work.contains { $0.stage == s && $0.id == drag?.id } ? 1 : 0)
              .onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named("board"))
              } action: {
                columns[s] = $0
              }
            }
          }.coordinateSpace(name: "board")
        }
        Text("Перетащи задачу в другой столбец или выбери статус правой кнопкой.").foregroundStyle(
          UI.muted
        ).font(.system(size: 13))
      } else {
        ForEach(m.work.indices, id: \.self) { i in
          Rule()
          let taskID = m.work[i].id
          HStack(alignment: .top, spacing: 8) {
            if !m.work[i].parts.isEmpty {
              Icon(
                folded.contains(taskID) ? "chevron.right" : "chevron.down",
                folded.contains(taskID) ? "Показать подзадачи" : "Скрыть подзадачи", 11
              ) {
                withAnimation(.easeOut(duration: 0.15)) {
                  if !folded.insert(taskID).inserted { folded.remove(taskID) }
                }
              }.offset(y: -5)
            } else {
              Color.clear.frame(width: 28, height: 1)
            }
            item(i)
          }
          ForEach(folded.contains(taskID) ? [] : m.work[i].parts) { p in
            Button {
              if let j = m.work[i].parts.firstIndex(where: { $0.id == p.id }) {
                m.work[i].parts[j].done.toggle()
              }
            } label: {
              Label(p.name, systemImage: p.done ? "checkmark.square.fill" : "square")
                .foregroundStyle(UI.muted).strikethrough(p.done).multilineTextAlignment(.leading)
            }.padding(.leading, 56)
          }
        }
      }
    }
  }
  func item(_ i: Int) -> some View {
    let t = m.work[i]
    return Button {
      m.select(i)
    } label: {
      VStack(alignment: .leading, spacing: 7) {
        HStack {
          Image(systemName: t.stage.icon).foregroundStyle(t.stage.color)
          Text(t.code).foregroundStyle(UI.muted)
          Spacer()
          if !t.parts.isEmpty {
            Text("\(t.completed)/\(t.parts.count)").foregroundStyle(UI.muted)
          }
        }.font(.system(size: 12.5))
        Text(t.name).fontWeight(.medium).multilineTextAlignment(.leading).fixedSize(
          horizontal: false, vertical: true)
        if t.who != "Я" || t.due != TaskDeadline.none {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { metadata(t) }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 5) { metadata(t) }
          }.font(.system(size: 12.5)).foregroundStyle(UI.muted)
        }
      }.contentShape(Rectangle())
    }.contextMenu {
      Button("Удалить задачу", role: .destructive) { m.removal = .task(t.id) }
      ForEach(Stage.allCases, id: \.self) { s in Button(s.rawValue) { m.work[i].stage = s } }
    }
  }

  @ViewBuilder private func metadata(_ task: Work) -> some View {
    if task.who != "Я" {
      GlyphLabel(task.who, systemImage: "person").lineLimit(1).help(task.who)
    }
    if task.due != TaskDeadline.none {
      let today = m.host?.today ?? Date()
      let overdue = task.isOverdue(on: today)
      GlyphLabel(TaskDeadline.label(task.due, now: today), systemImage: "calendar")
        .foregroundStyle(overdue ? UI.danger : UI.muted).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel((overdue ? "Срок прошёл, " : "Срок, ") + task.due)
    }
  }
}
struct Palette: View {
  @Environment(Library.self) var library
  @Environment(Model.self) var m
  @State var query = ""
  @State private var matches: [PaletteHit] = []
  @State private var highlighted: PaletteSelection?
  private struct Request: Equatable {
    let project: UUID
    let words: String
  }
  private var request: Request { Request(project: m.uid, words: query.clean) }
  @State private var matchedQuery: Request?
  @State private var searching = false
  @State private var searchProblem = ""
  @State private var selectionExpired = false
  @State var idx = 0
  @FocusState var typing: Bool
  struct Result {
    let name: String, icon: String, section: String, run: () -> Void
    let excerpt: SourceExcerpt?
    let key: PaletteSelection.Key
    init(_ name: String, _ icon: String, _ section: String, key: PaletteSelection.Key? = nil,
         excerpt: SourceExcerpt? = nil, _ run: @escaping () -> Void) {
      self.key = key ?? .action(name)
      self.excerpt = excerpt
      self.name = name
      self.icon = icon
      self.section = section
      self.run = run
    }
  }
  var results: [Result] {
    var a = [
      Result("Новый чат", "square.and.pencil", "Действия") { m.newChat() },
      Result("Создать проект", "folder.badge.plus", "Действия") { library.creating = true },
      Result("Входящие", "tray", "Действия") {
        m.expanded = false
        m.inbox = true
      },
      Result("Источники", "books.vertical", "Действия") { m.open(.files) },
      Result("Новая задача", "plus", "Действия") { m.newTask() },
    ]
    for c in m.threads where query.isEmpty || c.title.localizedCaseInsensitiveContains(query) ||
      c.question.localizedCaseInsensitiveContains(query) || c.answer.localizedCaseInsensitiveContains(query) ||
      c.messages.contains(where: { $0.question.localizedCaseInsensitiveContains(query) || $0.answer.localizedCaseInsensitiveContains(query) }) {
      a.append(Result(c.title, "bubble.left", "Диалоги", key: .thread(c.id)) { m.show(c.id) })
    }
    for (i, t) in m.work.enumerated() where query.isEmpty ||
      [t.code, t.name, t.note, t.who, t.due, t.stage.rawValue].contains(where: { $0.localizedCaseInsensitiveContains(query) })
      || t.parts.contains(where: { $0.name.localizedCaseInsensitiveContains(query) }) {
      a.append(Result(t.code + "   " + t.name, "checkmark.circle", "Задачи", key: .task(t.id)) { m.select(i) })
    }
    for doc in m.availableDocuments where query.isEmpty || doc.title.localizedCaseInsensitiveContains(query)
      || doc.filename.localizedCaseInsensitiveContains(query) {
      a.append(Result(doc.title, "doc.text", "Документы", key: .source(Attachment(doc))) { m.view(Attachment(doc)) })
    }
    for doc in m.docs where query.isEmpty || doc.matches(query) {
      let phrase = query.clean
      a.append(Result(doc.url.lastPathComponent, "doc.text", "Документы", key: .source(Attachment(doc)),
                      excerpt: SourceExcerpt(doc.text, matching: phrase)) {
        var link = Attachment(doc)
        link.segmentKey = SourceExcerpt.passage(doc.text, matching: phrase)
        m.view(link)
      })
    }
    for t in m.recordings where query.isEmpty || t.name.localizedCaseInsensitiveContains(query) {
      a.append(Result(t.name + " · " + t.displayDate, "waveform", "Материалы", key: .source(Attachment(t))) { m.view(Attachment(t)) })
    }
    for t in m.meetings where t.matches(query) {
      let phrase = query.clean
      a.append(Result(t.name, "waveform", "Материалы", key: .source(Attachment(t)), excerpt: SourceExcerpt(t.text, matching: phrase)) {
        var link = Attachment(t)
        link.segmentKey = SourceExcerpt.passage(t.text, matching: phrase)
        m.view(link)
      })
    }
    for p in m.exampleSources(query) {
      a.append(Result(p.title, p.icon, "Материалы", key: .source(Attachment(p)), excerpt: SourceExcerpt(Sample.content(p), matching: query)) {
        m.view(Sample.source(p, query))
      })
    }
    if matchedQuery == request {
      for hit in matches where m.canCite([hit.link]) {
        let ref = hit.link
        a.append(Result(ref.name, ref.kind.icon, "Совпадения в источниках", key: .source(ref), excerpt: hit.excerpt) {
          guard m.canCite([ref]) else { m.warning = "Источник изменился. Повтори поиск."; return }
          m.view(ref)
        })
      }
    }
    return a.filter { query.isEmpty || $0.section != "Действия" || $0.name.localizedCaseInsensitiveContains(query) }
  }

  private func selection(_ result: Result) -> PaletteSelection {
    PaletteSelection(project: m.uid, query: query, key: result.key)
  }

  /// A field editor can retain its original submit closure. Keep only the
  /// identity of the highlighted row in State, never an index into fresh data.
  private func openSelection(_ clicked: PaletteSelection? = nil) {
    guard m.search else { return }
    guard let chosen = clicked ?? highlighted, chosen.query == query, chosen.project == m.uid else {
      typing = true
      return
    }
    let live = results
    guard let index = chosen.index(in: live.map(selection)) else {
      selectionExpired = true
      typing = true
      return
    }
    m.search = false
    live[index].run()
  }

  @MainActor private func locate(_ snapshot: Request) async {
    let q = snapshot.words
    matches = []
    matchedQuery = nil
    searchProblem = ""
    searching = false
    guard !q.isEmpty, m.linked, let provider = m.knowledge else { return }
    searching = true
    defer { if !Task.isCancelled { searching = false } }
    do {
      try await Task.sleep(for: .milliseconds(240))
      let found = try await provider.lookup(snapshot.project, WorkspaceLookup(q))
      try Task.checkCancellation()
      guard snapshot == request else { return }
      let links = try await m.resolvedMatches(found.entries, within: [snapshot.project])
      try Task.checkCancellation()
      guard snapshot == request else { return }
      matchedQuery = snapshot
      matches = zip(found.entries, links).compactMap { entry, link in
        link.map { PaletteHit(entry, link: $0, query: q) }
      }
      if found.incomplete || matches.count < found.entries.count {
        searchProblem = "Часть источников пока недоступна."
      }
    } catch is CancellationError { return }
    catch { if !Task.isCancelled { searchProblem = error.localizedDescription } }
  }

  var body: some View {
    let entries = results
    let cursor = entries.indices.contains(idx) ? selection(entries[idx]) : nil
    ZStack {
      Color.black.opacity(0.085).onTapGesture { m.search = false }
      VStack(spacing: 0) {
        GlyphLabel(m.name, systemImage: "folder").foregroundStyle(UI.muted).font(.system(size: 13))
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 17).padding(
            .top, 14)
        TextField("Поиск по проекту", text: $query).textFieldStyle(.plain).font(.system(size: 17))
          // Reserve the focused editor's line box before AppKit installs it.
          .focused($typing).frame(minHeight: 21).padding(17).task {
            try? await Task.sleep(for: .milliseconds(35))
            typing = true
          }.onChange(of: query) {
            idx = 0
            selectionExpired = false
          }
          .task(id: request) { await locate(request) }
          .onKeyPress(.return, phases: .down) { _ in
            if (library.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return .ignored }
            openSelection()
            return .handled
          }
          .onSubmit { openSelection() }
          .onChange(of: cursor, initial: true) { _, next in highlighted = next }
        Rule()
        ScrollViewReader { proxy in
          ScrollView {
            VStack(alignment: .leading, spacing: 1) {
              if selectionExpired {
                Text("Результат изменился или больше недоступен. " + (entries.isEmpty ? "Повтори поиск." : "Выбери другую строку."))
                  .foregroundStyle(UI.muted).padding(10)
              } else if entries.isEmpty && !searching && searchProblem.isEmpty {
                Text("Ничего не найдено").foregroundStyle(UI.muted).padding()
              }
              if searching { ProgressView("Ищу в источниках…").controlSize(.small).padding(10) }
              if !searchProblem.isEmpty { Text(searchProblem).foregroundStyle(UI.muted).padding(10) }
              ForEach(entries.indices, id: \.self) { i in
                let result = entries[i]
                if i == 0 || entries[i - 1].section != result.section {
                  Text(result.section).font(.system(size: 13)).foregroundStyle(UI.muted).padding(
                    .leading, 12
                  ).padding(.top, 13).padding(.bottom, 6)
                }
                let row = selection(result)
                Button {
                  openSelection(row)
                } label: {
                  HStack {
                    Glyph(result.icon, 16).frame(width: 20)
                    VStack(alignment: .leading, spacing: 3) {
                      Text(verbatim: result.name).lineLimit(1).truncationMode(.middle)
                      if let excerpt = result.excerpt {
                        Text(excerpt.styled).font(.system(size: 13)).foregroundStyle(UI.muted)
                          .multilineTextAlignment(.leading).lineLimit(2).lineSpacing(1)
                      }
                    }
                    Spacer(minLength: 6)
                    Glyph("return", 14).foregroundStyle(UI.muted)
                      .opacity(i == idx ? 1 : 0).accessibilityHidden(true)
                  }.padding(.horizontal, 10).padding(.vertical, result.excerpt == nil ? 0 : 8)
                    .frame(minHeight: 35).hover(i == idx)
                }.id(i)
              }
            }.padding(6)
          }.frame(height: 368).onChange(of: query) { _, _ in proxy.scrollTo(0, anchor: .top) }
            .onChange(of: idx) { _, i in proxy.scrollTo(i) }
        }
      }.frame(width: 670).background(UI.paper, in: RoundedRectangle(cornerRadius: 17)).overlay(
        RoundedRectangle(cornerRadius: 17).stroke(UI.line)
      )
      .shadow(color: .black.opacity(0.14), radius: 25, y: 12)
      .onKeyPress(.downArrow) {
        if !entries.isEmpty { selectionExpired = false }
        idx = min(idx + 1, max(0, entries.count - 1))
        return .handled
      }
      .onKeyPress(.upArrow) {
        if !entries.isEmpty { selectionExpired = false }
        idx = max(0, idx - 1)
        return .handled
      }
      .onKeyPress(.escape) {
        m.search = false
        return .handled
      }
    }
  }
}
