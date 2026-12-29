import SwiftUI

struct Inspector: View {
  @Environment(Model.self) var m
  @State private var player: (any WorkspacePlayback)?

  private var listeningVisit: UUID? {
    guard m.pane == .meeting, !m.listing, let id = m.viewedRecording,
          m.recordings.contains(where: { $0.id == id && $0.hasAudio }) else { return nil }
    return m.recordingVisit
  }

  private func stopListening() {
    player?.stop()
    player = nil
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        if m.expanded { Spacer().frame(width: 77) }
        GeometryReader { geo in
          let short = geo.size.width < CGFloat(119 * m.tabs.count + 24)
          ScrollViewReader { proxy in
            ScrollView(.horizontal) {
              HStack(spacing: 4) {
                ForEach(m.tabs) { p in
                  HStack(spacing: 2) {
                    Button {
                      m.open(p)
                    } label: {
                      HStack(spacing: 7) {
                        Glyph(p.icon, 15)
                        if p == m.pane || !short {
                          Text(
                            p == .tasks
                              ? "Задачи проекта"
                              : p == .meeting && m.listing ? "Встречи" : p.rawValue
                          ).lineLimit(1)
                        }
                      }.padding(.leading, 9).frame(height: 28).contentShape(Rectangle())
                    }.tip(p == .meeting ? "Встречи" : p.title).accessibilityLabel(
                      p == .tasks ? "Задачи проекта" : p.rawValue)
                    if m.pane == p {
                      Icon("xmark", "Закрыть вкладку", 10) { m.close(p) }.foregroundStyle(UI.muted)
                    }
                  }.padding(.trailing, m.pane == p ? 0 : 9).hover(m.pane == p).id(
                    p)
                }
              }
            }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
              .onChange(of: m.pane, initial: true) { _, p in proxy.scrollTo(p) }
          }
        }.frame(height: 28)
        Popup("Открыть или создать", width: 272) {
          Glyph("plus", 17).frame(width: 28, height: 28)
        } items: {
          MenuTitle("Создать")
          OptionRow("square.and.pencil", "Новый чат", "⌘N") { m.newChat() }
          OptionRow("checklist", "Новая задача", "⇧⌘N") { m.newTask() }
          Rule().padding(.vertical, 5)
          MenuTitle("Открыть в панели")
          OptionRow("list.bullet.indent", "Задачи проекта") { m.open(.tasks) }
          OptionRow("waveform", "Встречи проекта") { m.meetingsList() }
          OptionRow("books.vertical", "Источники проекта") { m.open(.files) }
          OptionRow("magnifyingglass", "Поиск по проекту", "⌘K") { m.search = true }
        }
        Icon(
          m.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
          m.expanded ? "Вернуться к диалогу" : "Развернуть", 12
        ) { m.expanded.toggle() }
        Icon("sidebar.right", "Скрыть правую панель") { m.toggleRight() }
      }.font(.system(size: 13)).bar()
      if m.runReturn != nil {
        Button { m.returnToRun() } label: {
          GlyphLabel("К результату сценария", systemImage: "arrow.left")
            .padding(6).hover()
        }.buttonStyle(Press()).font(.system(size: 14)).accessibilityIdentifier("automation.backToRun")
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 8)
      }
      GeometryReader { g in
        ScrollViewReader { scroll in
        ScrollView {
          Group {
            switch m.pane {
            case .task: if !m.work.isEmpty { TaskPage(m: m).id(m.task.id) }
            case .files: SourcesPage()
            case .file:
              if let link = m.readingDocument {
                LibraryDocumentPage(attachment: link, scroll: scroll).id(m.documentVisit)
              } else { FilePage(scroll: scroll).id(m.documentVisit) }
            case .meeting:
              if m.listing {
                Meetings()
              } else if let id = m.viewedRecording {
                RecordingTranscript(id: id, scroll: scroll, player: $player).id(m.recordingVisit)
              } else if let t = m.meetings.first(where: { $0.id == m.viewedMeeting }) {
                VStack(alignment: .leading, spacing: 16) {
                  MeetingPath()
                  Text(t.name).font(.title)
                  Button("Обсудить в чате") { m.attach(Attachment(t)) }.buttonStyle(Pill())
                  Rule()
                  LocalPassageViewer(text: t.text, key: m.segmentKey, scroll: scroll).id(m.recordingVisit)
                }
              } else if m.demo {
                Meeting()
              } else {
                Meetings()
              }
            case .doc: Document()
            case .tasks: TaskList(width: g.size.width)
            }
          }.frame(maxWidth: m.board && m.pane == .tasks ? 1120 : 706, alignment: .leading)
            .padding(.horizontal, g.size.width < 480 ? 20 : 32).padding(.vertical, 28).frame(
              maxWidth: .infinity, alignment: .center)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if let player, listeningVisit != nil {
            WorkspacePlayerBar(player: player, close: stopListening)
              .frame(maxWidth: 706).padding(.horizontal, g.size.width < 480 ? 20 : 32)
              .padding(.vertical, 12).frame(maxWidth: .infinity).background(UI.paper)
              .overlay(alignment: .top) { Rule() }
          }
        }
        .id(m.pane.rawValue + String(m.listing) + m.moment).transition(.opacity)
        }
      }
    }.animation(.easeOut(duration: 0.14), value: m.pane)
      .onChange(of: listeningVisit) { _, _ in stopListening() }
      .onDisappear { stopListening() }
  }
}
struct Heading: View {
  var text: String
  init(_ text: String) { self.text = text }
  var body: some View { Text(text).font(.system(size: 15, weight: .semibold)) }
}
struct TaskPage: View {
  let m: Model
  @FocusState var part: Bool
  @FocusState var title: Bool
  @State var titleDraft = TaskTitleEdit()
  var body: some View {
    @Bindable var m = m
    let i = m.selected
    let t = m.task
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 7) {
        Button {
          m.open(.tasks)
        } label: {
          GlyphLabel(m.name, systemImage: "folder")
        }
        Glyph("chevron.right", 10).font(.system(size: 9))
        Text(t.code)
        Spacer()
        Popup("Действия с задачей") {
          Glyph("ellipsis").frame(width: 26, height: 24)
        } items: {
          OptionRow("pencil", "Переименовать") { title = true }
          OptionRow("doc.on.doc", "Скопировать название") { m.copy(t.name) }
          OptionRow("doc.text", "Скопировать Markdown") {
            m.copy(
              "## " + t.name + "\n\n" + t.note + "\n\n"
                + t.parts.map { ($0.done ? "- [x] " : "- [ ] ") + $0.name }.joined(separator: "\n"))
          }
          OptionRow("checklist", "Задачи проекта") { m.open(.tasks) }
          Rule().padding(.vertical, 5)
          OptionRow("trash", "Удалить задачу") { m.removal = .task(t.id) }.foregroundStyle(UI.danger)
        }
      }.font(.system(size: 13)).foregroundStyle(UI.muted)
      TextField("Название задачи", text: Binding(
        get: { titleDraft.text ?? t.name },
        set: { m.renameTask(t.id, to: titleDraft.update($0, original: t.name)) }
      ), axis: .vertical).textFieldStyle(.plain)
        .font(.system(size: 23, weight: .semibold)).padding(.top, 12).focused($title)
        .onChange(of: title) { _, active in if !active { titleDraft = TaskTitleEdit() } }
        .onKeyPress(.return) { title = false; return .handled }
      if titleDraft.text?.clean.isEmpty == true {
        Text("Введи название. Пока сохранено прежнее.").font(.system(size: 13)).foregroundStyle(UI.muted)
      }
      Color.clear.frame(height: 19)
      field("circle.dashed", "Статус") {
        Choice(
          "Статус", Stage.allCases.map(\.rawValue),
          value: Binding(
            get: { m.work[i].stage.rawValue },
            set: { m.work[i].stage = Stage(rawValue: $0) ?? .planned })
        ) {
          Image(systemName: t.stage.icon).foregroundStyle(t.stage.color)
          Text(t.stage.rawValue)
        }
      }
      field("person", "Исполнитель") { AssigneeMenu(target: .existing(t.id)) }
      field("calendar", "Срок") { DeadlineMenu(target: .existing(t.id)) }
      if let origin = t.origin, let index = m.originThread(origin) {
        field("bubble.left", "Из чата") {
          Button { m.openOrigin(origin) } label: {
            Text(m.threads[index].title).lineLimit(1).foregroundStyle(UI.blue)
              .padding(.horizontal, 6).frame(height: 29).hover()
          }.accessibilityLabel("К ответу в чате «\(m.threads[index].title)»")
        }
      }
      Rule().padding(.vertical, 22)
      Heading("Описание").padding(.bottom, 10)
      TextField("Добавить описание", text: $m.work[i].note, axis: .vertical).font(
        .system(size: 14.5)
      ).lineSpacing(5).textFieldStyle(.plain).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 9) {
        Heading("Подзадачи")
        if !t.parts.isEmpty {
          Text("\(t.completed) из \(t.parts.count)").font(.system(size: 13)).foregroundStyle(
            UI.muted)
        }
        Spacer()
        Icon("plus", "Добавить подзадачу") { start() }.foregroundStyle(UI.muted)
      }.padding(.top, 24).padding(.bottom, 5)
      ForEach($m.work[i].parts) { $p in
        HStack(spacing: 10) {
          Button {
            p.done.toggle()
          } label: {
            Image(systemName: p.done ? "checkmark.square.fill" : "square").font(.system(size: 15))
              .foregroundStyle(UI.muted)
          }.accessibilityLabel(p.done ? "Возобновить" : "Завершить")
          TextField("Подзадача", text: $p.name, axis: .vertical).textFieldStyle(.plain)
            .strikethrough(p.done).foregroundStyle(p.done ? UI.muted : Color.primary)
        }.padding(.vertical, 8).contextMenu {
          Button("Скопировать") { m.copy(p.name) }
          Button("Удалить подзадачу", role: .destructive) {
            let id = p.id
            m.work[i].parts.removeAll { $0.id == id }
          }
        }
      }
      if m.addingPart {
        HStack {
          Glyph("square", 16).foregroundStyle(UI.muted)
          TextField("Название подзадачи", text: $m.draftPart).textFieldStyle(.plain).focused($part)
            .onSubmit { m.addPart() }.task {
              do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
              if m.addingPart && m.pane == .task && !m.search { part = true }
            }
          Icon("xmark", "Отменить", 11) {
            m.cancelPart()
          }
          Icon("return", "Добавить", 13) { m.addPart() }
        }.padding(.top, 4)
      } else {
        Button {
          start()
        } label: {
          GlyphLabel("Добавить подзадачу", systemImage: "plus").foregroundStyle(UI.muted).frame(
            height: 32)
        }
      }
      if let links = t.links, !links.isEmpty {
        Rule().padding(.vertical, 18)
        Heading("Материалы")
        ForEach(links, id: \.self) { a in
          Button {
            m.view(a)
          } label: {
            GlyphLabel(a.name, systemImage: a.kind.icon).foregroundStyle(UI.blue).padding(
              .vertical, 8)
          }
        }
      }
      if m.demo && [23, 24, 25, 26].contains(t.id) {
        Rule().padding(.vertical, 22)
        Heading("Материалы").padding(.bottom, 10)
        Button {
          m.view(.talk("32:14"))
        } label: {
          HStack {
            GlyphLabel("Архитектура модели платежей", systemImage: "waveform")
            Spacer()
            Text("32:14").monospacedDigit().foregroundStyle(UI.muted)
          }
        }.frame(minHeight: 32)
        Button {
          m.open(.doc)
        } label: {
          HStack {
            GlyphLabel("Схема обработки платежа", systemImage: "doc.text")
            Spacer()
            Text("Версия 2").foregroundStyle(UI.muted)
          }
        }.frame(minHeight: 32)
      }
    }
  }

  func start() {
    m.addingPart = true
  }
  func field<V: View>(_ icon: String, _ label: String, @ViewBuilder _ value: () -> V) -> some View {
    HStack(spacing: 0) {
      HStack(spacing: 9) {
        Glyph(icon, 16).frame(width: 16)
        Text(label)
      }.foregroundStyle(UI.muted).frame(width: 142, alignment: .leading)
      value()
    }.frame(minHeight: 33)
  }
}
struct Meeting: View {
  @Environment(Model.self) var m
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      MeetingPath()
      Text(Detail.meeting.title).font(.system(size: 23, weight: .semibold))
      Text("Выдержка из записи продолжительностью 42 минуты").foregroundStyle(UI.muted)
      Rule()
      ForEach(Sample.lines, id: \.0) { line in speech(line.0, line.1, line.2, line.0 == m.moment) }
      Rule()
      RelatedTask()
    }
  }
  func speech(_ stamp: String, _ name: String, _ text: String, _ active: Bool = false) -> some View
  {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(stamp).monospacedDigit().foregroundStyle(active ? UI.blue : UI.muted)
        Text(name).fontWeight(.medium)
        Spacer()
        Icon("text.quote", "Обсудить цитату", 13) {
          m.threads[m.current].draft = "«" + text + "»\n"
          m.attach(.talk(stamp))
          m.expanded = false
          m.focusPrompt += 1
        }.foregroundStyle(UI.muted)
      }
      Text(text).lineSpacing(5).textSelection(.enabled)
    }.padding(.horizontal, 12).padding(.vertical, 9).background(
      active ? Color.blue.opacity(0.065) : .clear, in: RoundedRectangle(cornerRadius: 9)
    ).padding(.horizontal, -12)
  }
}
struct Document: View {
  @Environment(Model.self) var m
  var body: some View {
    VStack(alignment: .leading, spacing: 17) {
      GlyphLabel(m.name + "  ›  Документ · версия 2", systemImage: "doc.text").foregroundStyle(
        UI.muted)
      Text(Detail.doc.title).font(.system(size: 23, weight: .semibold))
      Text("Фрагмент технического описания").foregroundStyle(UI.muted)
      Rule()
      Heading("Подготовка данных")
      Text(Sample.intro).lineSpacing(5).textSelection(.enabled)
      Heading("Обработка платежа").padding(.top, 8)
      ForEach(
        Sample.steps,
        id: \.self
      ) { step in
        HStack(spacing: 12) {
          Image(systemName: "arrow.turn.down.right").foregroundStyle(UI.muted)
          Text(step)
        }
      }
      Rule()
      Heading("Решение на встрече")
      Text(Sample.result).lineSpacing(5)
      Button {
        m.view(.talk("32:14"))
      } label: {
        GlyphLabel("Открыть реплику Антона в 32:14", systemImage: "waveform").foregroundStyle(
          UI.blue)
      }
      RelatedTask()
    }
  }
}
struct RelatedTask: View {
  @Environment(Model.self) var m
  var body: some View {
    if let idx = m.work.firstIndex(where: { $0.id == 24 }) {
      Button {
        m.select(idx)
      } label: {
        GlyphLabel(m.work[idx].name, systemImage: "checkmark.circle").foregroundStyle(UI.blue)
      }
    }
  }
}
