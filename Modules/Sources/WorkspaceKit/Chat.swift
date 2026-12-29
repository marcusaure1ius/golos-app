import SwiftUI

private struct ChatBounds: Equatable {
  var viewport: CGSize
  var contentHeight: CGFloat
  var atEnd: Bool
}

struct Chat: View {
  @Environment(Model.self) var m
  @Environment(Library.self) private var library
  @Environment(Layers.self) var layers
  let nav: Bool
  @FocusState var writing: Bool
  @State var dropping = false
  @State var voice = Voice()
  @State var pick = false
  @State private var copied: UUID?
  @State private var copyFeedback: Task<Void, Never>?
  var body: some View {
    @Bindable var m = m
    let c = m.threads[m.current]
    VStack(spacing: 0) {
      HStack(spacing: 5) {
        if !nav {
          Spacer().frame(width: 77)
          Icon("sidebar.left", "Показать меню") {
            m.side = true
            if m.compact { m.right = false }
          }
        }
        Popup("Меню чата", width: 242) {
          HStack(spacing: 8) {
            Text(c.title).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
            Glyph("chevron.down", 12)
          }.padding(.horizontal, 8).frame(height: 29)
        } items: {
          m.options(c)
        }
        Spacer(minLength: 0)
        Icon("magnifyingglass", "Поиск   ⌘K") { m.search = true }
        Icon("list.bullet", "Задачи проекта") { m.open(.tasks) }
        if !m.right { Icon("sidebar.right", "Показать правую панель") { m.toggleRight() } }
      }.bar()
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            if !c.question.isEmpty {
              bubble(c.question).id(c.token?.uuidString ?? "initial")
              MarkdownAnswer(text: c.answer)
              if c.topic == 24 {
                VStack(alignment: .leading, spacing: 9) {
                  reference(.meeting, "Встреча «Архитектура модели платежей»", time: "32:14")
                  reference(.meeting, "Открытый вопрос об окне наблюдения", time: "32:38")
                  reference(.meeting, "Проверка расчёта на выборке", time: "33:05")
                  reference(.doc, "Документ «Схема обработки платежа», версия 2")
                }.padding(.top, 18)
              } else if let idx = m.work.firstIndex(where: { $0.id == c.topic }) {
                Button {
                  m.select(idx)
                } label: {
                  Label(
                    m.work[idx].code + "  " + m.work[idx].name, systemImage: "checkmark.circle"
                  ).foregroundStyle(UI.blue)
                }.padding(.top, 18)
              }
              actions(
                c.answer,
                c.topic == 24
                  ? Model.decisionSources + [.init(.doc)]
                  : m.work.filter { $0.id == c.topic }.map(Attachment.init), origin: c.token)
            } else if c.messages.isEmpty {
              VStack(alignment: .leading, spacing: 5) {
                Text(m.name).font(.system(size: 24, weight: .medium))
                if !m.about.isEmpty { Text(m.about).lineSpacing(4).foregroundStyle(UI.muted) }
                if m.demo {
                  ForEach(
                    [
                      "Что решили на встрече?", "Что исправить в схеме?",
                      "Какие задачи ещё открыты?",
                    ], id: \.self
                  ) { q in
                    Button {
                      m.threads[m.current].draft = q
                      m.send()
                    } label: {
                      GlyphLabel(q, systemImage: "bubble.left").foregroundStyle(UI.muted)
                        .quickAction()
                    }
                  }
                } else {
                  Button {
                    m.newTask()
                  } label: {
                    GlyphLabel("Создать задачу", systemImage: "plus.square").quickAction()
                  }
                  Button {
                    m.open(.files)
                  } label: {
                    GlyphLabel("Добавить материалы", systemImage: "books.vertical").quickAction()
                  }
                }
              }.padding(.top, 72)
            }
            ForEach(c.messages) { message in
              if let notice = message.notice {
                Text(notice).font(.system(size: 13)).padding(10).background(
                  UI.faint, in: RoundedRectangle(cornerRadius: 10)
                ).frame(maxWidth: .infinity, alignment: .trailing).padding(.top, 10)
              }
              if !message.files.isEmpty {
                attachments(message.files, editable: false).padding(.top, 18)
              }
              bubble(message.question).padding(.top, message.files.isEmpty ? 24 : 5).id(message.id.uuidString)
              if message.status == .prepared, let card = m.previews[message.id] {
                GenerationCard(id: message.id, preview: card) {
                  // Once expansion has completed, show the whole short card or
                  // the beginning of a long one. Never jump in a different chat.
                  guard m.threads[m.current].id == c.id, m.previews[message.id]?.id == card.id,
                        m.focusedAnswer == nil else { return }
                  withAnimation(.easeOut(duration: 0.14)) { proxy.scrollTo(card.id, anchor: .top) }
                }.id(card.id)
              } else if let progress = m.agentProgress[message.id], message.status?.pending == true {
                AgentProgressView(id: message.id, progress: progress)
              } else if message.status?.pending == true {
                HStack(spacing: 10) {
                  ProgressView().controlSize(.small)
                  Text(message.status == .generating ? "Голос готовит ответ" : "Ищу в материалах")
                    .foregroundStyle(UI.muted)
                  Button("Остановить") { m.stopReply(message.id) }.buttonStyle(Pill())
                }.padding(.top, 16)
              } else {
                if let provider = message.provider {
                  Text(provider).font(.system(size: 12.5)).foregroundStyle(UI.muted).padding(.top, 16)
                }
                if let tools = message.agentTools, !tools.isEmpty {
                  AgentHistory(tools: tools)
                }
                MarkdownAnswer(text: m.displayedAnswer(message)).transition(.opacity)
                ForEach(Array(message.citations.enumerated()), id: \.offset) { index, a in
                  Button {
                    m.view(a)
                  } label: {
                    HStack {
                      if message.citations.count > 1 { Text("[\(index + 1)]").monospacedDigit() }
                      Glyph(a.kind.icon)
                      Text(a.kind == .tasks ? a.name : (a.label + "  " + a.name)).multilineTextAlignment(.leading)
                    }.foregroundStyle(UI.blue)
                  }.padding(.top, 12)
                }
                if let detail = message.detail {
                  Text(detail).font(.system(size: 13)).foregroundStyle(UI.muted).lineSpacing(3).padding(.top, 9)
                }
                if message.status == .failed || message.status == .stopped {
                  HStack {
                    Button("Вернуть в поле ввода") { m.restoreQuestion(message.id) }.buttonStyle(Pill())
                    if message.status == .failed, message.requiresConnectionSettings == true {
                      Button("Подключения") { WorkspaceAction.preferences(.connections) }.foregroundStyle(UI.blue)
                    }
                  }.padding(.top, 12)
                } else if message.agentReviewPending == true || message.agentSavedTasks != nil {
                  AgentActions(message: message).padding(.top, 14)
                } else if message.proposedTitle != nil {
                  ProposalAction(message: message).padding(.top, 12)
                } else {
                  actions(message.answer, message.citations + message.files, origin: message.id,
                          memoryProject: message.memoryProjectID)
                }
              }
            }
            Color.clear.frame(height: 30).id("end")
          }.font(.system(size: 15)).frame(maxWidth: 736, alignment: .leading).padding(
            .horizontal, 17
          ).padding(.top, 26).frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: ChatBounds.self) { view in
          ChatBounds(viewport: view.containerSize, contentHeight: view.contentSize.height,
                     atEnd: view.contentSize.height - view.visibleRect.maxY < 40)
        } action: { old, new in
          if old.atEnd, old.viewport != .zero, !new.atEnd,
             old.viewport != new.viewport || old.contentHeight != new.contentHeight {
            if m.focusedAnswer == nil { proxy.scrollTo("end", anchor: .bottom) }
          }
        }
        .id(c.id).task(id: m.focusedAnswer) {
          guard let target = m.focusedAnswer, m.originThread(target) == m.current else { return }
          do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
          guard m.focusedAnswer == target else { return }
          withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(target.uuidString, anchor: .top) }
          m.focusedAnswer = nil
        }.task(id: c.messages.last.map { $0.id.uuidString + ($0.status?.rawValue ?? "") }) {
          guard !c.messages.isEmpty, m.focusedAnswer == nil else { return }
          do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
          if m.focusedAnswer == nil { proxy.scrollTo("end", anchor: .bottom) }
        }
      }
      composer.fixedSize(horizontal: false, vertical: true)
      .anchorPreference(key: ComposerBounds.self, value: .bounds) { $0 }
      .onDisappear {
        voice.cancel()
      }.onChange(of: c.id) { voice.cancel() }.onChange(of: m.search) { voice.cancel() }
      .overlay {
        if dropping { RoundedRectangle(cornerRadius: 22).stroke(UI.blue, lineWidth: 1.5) }
      }
      .dropDestination(for: URL.self) { urls, _ in
        m.receive(urls, index: false)
        return true
      } isTargeted: {
        dropping = $0
      }
      .sheet(isPresented: $pick) { AttachmentPicker().environment(m) }
      .padding(.top, 6).padding(.horizontal, 16).padding(.bottom, 15)
    }
  }
  func bubble(_ text: String) -> some View {
    HStack {
      Spacer(minLength: 34)
      Text(text).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 12).background(
          UI.faint, in: RoundedRectangle(cornerRadius: 20)
        ).frame(maxWidth: 492, alignment: .trailing)
    }.padding(.bottom, 26)
  }
  func attachments(_ files: [Attachment], editable: Bool) -> some View {
    let many = files.count > 2
    return ScrollView(.vertical) {
      LazyVGrid(
        columns: Array(
          repeating: GridItem(.flexible(minimum: 80), spacing: 6), count: files.count > 1 ? 2 : 1),
        alignment: editable ? .leading : .trailing, spacing: 6
      ) {
        ForEach(files, id: \.self) { file in
          HStack(spacing: 4) {
            Button {
              m.view(file)
            } label: {
              HStack {
                Glyph(file.kind.icon, 18)
                VStack(alignment: .leading, spacing: 2) {
                  Text(file.name).fontWeight(.medium).lineLimit(1)
                  Text(file.label).foregroundStyle(UI.muted).font(.system(size: 12.5))
                }
              }.frame(maxWidth: files.count > 1 ? .infinity : 242, alignment: .leading)
            }
            if editable {
              Icon("xmark", "Убрать вложение", 10) {
                m.threads[m.current].attachments.removeAll { $0 == file }
              }
            }
          }.font(.system(size: 13)).padding(.vertical, 7).padding(.horizontal, 10).background(
            UI.faint, in: RoundedRectangle(cornerRadius: 11))
        }
      }
    }.frame(height: many ? 110 : 53).scrollDisabled(!many)
  }
  func actions(_ text: String, _ refs: [Attachment], origin: UUID?, memoryProject: UUID? = nil) -> some View {
    HStack(spacing: 2) {
      Icon(copied != nil && copied == origin ? "checkmark" : "doc.on.doc", "Скопировать ответ", 13) {
        m.copy(text)
        copied = origin
        copyFeedback?.cancel()
        copyFeedback = Task {
          do { try await Task.sleep(for: .seconds(1.3)) } catch { return }
          copied = nil
        }
      }
      Icon("text.quote", "Вставить в поле ввода", 14) {
        if !m.threads[m.current].draft.isEmpty { m.threads[m.current].draft += "\n" }
        m.threads[m.current].draft += text
        writing = true
      }
      if let memoryProject {
        if memoryProject == m.uid && m.linked {
          Icon("text.book.closed", "Открыть память проекта", 14) { m.browse(.memory(memoryProject)) }
        }
      } else if !m.noteChoices(in: refs).isEmpty {
        Icon("text.book.closed", "Сохранить в памяти проекта", 14) { m.beginNote(refs) }
      }
      if let task = m.taskFrom(origin) {
        Button {
          m.view(Attachment(task))
        } label: {
          GlyphLabel(task.code + " · " + task.name, systemImage: "checkmark.circle").lineLimit(1)
            .foregroundStyle(UI.blue).padding(.horizontal, 6).frame(height: 28).hover()
        }.font(.system(size: 13)).tip("Открыть задачу")
      } else {
        Icon("plus.square", "Создать задачу по ответу", 14) { m.propose(text, refs, origin: origin) }
      }
    }.foregroundStyle(UI.muted).padding(.leading, -6).padding(.top, 12)
  }
  func reference(_ ref: Detail, _ label: String, time: String = "", taskIndex: Int? = nil)
    -> some View
  {
    Button {
      if let index = taskIndex {
        m.select(index)
      } else if ref == .meeting {
        m.view(.talk(time))
      } else {
        m.open(ref)
      }
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Glyph(ref.icon, 15).frame(width: 15)
        Text(label).multilineTextAlignment(.leading)
        if !time.isEmpty { Text(time).monospacedDigit().font(.system(size: 13)) }
      }.foregroundStyle(UI.blue)
    }
  }
  // FocusState may lag behind the actual AppKit first responder on a paste.
  // Inspect the field editor after SwiftUI has applied the new draft and size.
  private func revealCaret() {
    guard let editor = library.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return }
    DispatchQueue.main.async { [weak editor, weak field = editor.delegate] in
      guard let editor, let field, editor.delegate === field,
            editor.window?.firstResponder === editor, !editor.hasMarkedText(),
            editor.string == m.threads[m.current].draft else { return }
      let selection = editor.selectedRange()
      guard selection.length == 0 else { return }
      editor.window?.contentView?.layoutSubtreeIfNeeded()
      editor.scrollRangeToVisible(selection)
      if selection.location == editor.string.utf16.count, editor.isFlipped {
        editor.scrollToVisible(NSRect(x: editor.bounds.minX, y: editor.bounds.maxY - 1, width: 1, height: 1))
      }
    }
  }

  var composer: some View {
    @Bindable var m = m
    let t = m.threads[m.current]
    let empty = t.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    // AppKit can estimate a six-line text field using 18pt rows even when
    // the actual field editor lays out this font on a 19pt baseline.
    let rows = t.draft.split(maxSplits: 5, omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    return VStack(alignment: .leading, spacing: 10) {
      if let note = m.draftBanner(for: t) {
        HStack {
          Text(note).font(.system(size: 13)).lineLimit(4)
          Spacer()
          Icon("xmark", "Убрать уведомление", 11) { m.threads[m.current].alertText = nil }
        }.padding(8).background(UI.faint, in: RoundedRectangle(cornerRadius: 10))
      }
      if voice.active {
        VoicePill(voice: voice).transition(.opacity.combined(with: .scale(scale: 0.96)))
      } else if !voice.hint.isEmpty {
        HStack {
          Glyph("waveform")
          Text(voice.hint).font(.system(size: 13))
          Spacer()
          Button("Настройки") { WorkspaceAction.preferences(voice.settingsPage) }.foregroundStyle(UI.blue)
          if !voice.active { Icon("xmark", "Скрыть", 11) { voice.stop() } }
        }.padding(5)
      }
      if m.importing {
        HStack { ProgressView().controlSize(.small); Text("Подготавливаю файлы…").foregroundStyle(UI.muted) }
      }
      if !t.attachments.isEmpty { attachments(t.attachments, editable: true) }
      if m.replyMode != .local && m.responding == nil { GenerationHint() }
      TextField(m.replyMode == .direct ? "Задай вопрос без материалов" : "Спроси Голос о проекте", text: $m.threads[m.current].draft, axis: .vertical)
        .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(2...)
        // AppKit estimates the height of an empty two-line editor inconsistently
        // when another field takes focus. Keep the placeholder at its resting
        // height. A real draft still grows with wrapping and explicit newlines.
        .frame(minHeight: t.draft.isEmpty ? 36 : (rows > 2 ? CGFloat(rows) * 19 + 3 : 0),
               maxHeight: t.draft.isEmpty ? 36 : 117, alignment: t.draft.isEmpty ? .top : .center)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in revealCaret() }
        .onChange(of: t.draft) { _, _ in revealCaret() }
        .focused($writing).padding(
          .horizontal, 5
        ).padding(.top, 5)
        .disabled(voice.active).onKeyPress(keys: [.return]) { key in
          if key.modifiers.contains(.shift) { return .ignored }
          m.send()
          return .handled
        }
        .task(id: m.focusPrompt) {
          guard m.focusPrompt != 0 else { return }
          do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
          m.focusPrompt = 0
          if !m.search && !m.settings && !m.inbox && !m.expanded { writing = true }
        }
      HStack(spacing: 6) {
        Popup("Прикрепить к сообщению", width: 249) {
          Glyph("plus", 19).frame(width: 28, height: 28)
        } items: {
          MenuTitle("Только к сообщению")
          OptionRow("paperclip", "Файлы") { m.choose(index: false) }
          OptionRow("photo", "Изображения") { m.choose(index: false, images: true) }
          OptionRow("folder", "Файлы из папки") { m.choose(index: false, folder: true) }
          Rule().padding(.vertical, 5)
          MenuTitle("Из проекта")
          OptionRow("books.vertical", "Выбрать материал") { pick = true }
          if m.demo {
            OptionRow("doc.text", "Документ со схемой") { m.attach(.init(.doc)) }
            OptionRow("waveform", "Встреча о модели") { m.attach(.init(.meeting)) }
          }
          Rule().padding(.vertical, 5)
          OptionRow("folder.badge.plus", "Добавить в источники") {
            m.open(.files)
            m.choose(index: true)
          }
        }
        if m.replyMode != .direct || !t.attachments.isEmpty { ScopeMenu(files: t.attachments) }
        Spacer(minLength: 0)
        AnswerOptions()
        Icon(
          voice.active ? "stop.fill" : "mic",
          voice.active ? "Остановить диктовку" : "Голосовой ввод", 16
        ) {
          if voice.active {
            voice.stop()
            writing = true
          } else {
            voice.start(m)
          }
        }.foregroundStyle(voice.active ? Color.red : Color.primary).disabled(voice.finishing)
          .onChange(of: voice.active) { previous, current in
            if previous && !current && voice.hint.isEmpty && !m.search && !m.settings { writing = true }
          }
        Button {
          if let active = m.responding { m.stopReply(active) } else { m.send() }
        } label: {
          Glyph(m.responding != nil ? "stop.fill" : "arrow.up", m.responding != nil ? 12 : 17).font(.system(size: 15, weight: .medium)).foregroundStyle(
            UI.paper
          ).frame(width: 28, height: 28).background(
            Color.primary.opacity(m.responding == nil && (empty || voice.active || m.importing || !m.hasAnswerScope) ? 0.34 : 1), in: Circle())
        }.disabled(
          m.responding == nil && (empty || voice.active || m.importing || !m.hasAnswerScope)
        ).tip(m.responding != nil ? "Остановить" : "Отправить   ↩")
          .accessibilityLabel(m.responding != nil ? "Остановить ответ" : "Отправить")
      }.font(.system(size: 13))
    }.animation(.easeOut(duration: 0.15), value: voice.active).padding(9).frame(maxWidth: 736)
      .background(UI.paper, in: RoundedRectangle(cornerRadius: 22)).overlay(
        RoundedRectangle(cornerRadius: 22).stroke(UI.line, lineWidth: 0.8)
      )
      .shadow(color: .black.opacity(0.07), radius: 13, y: 3)
  }
}
struct AttachmentPicker: View {
  @Environment(Model.self) var m
  @Environment(\.dismiss) var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Прикрепить из проекта").font(.title2)
        Spacer()
        Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          if m.demo {
            entry(Attachment(.meeting))
            entry(Attachment(.doc))
          }
          ForEach(m.recordings) { entry(Attachment($0), date: $0.displayDate) }
          ForEach(m.meetings) { entry(Attachment($0)) }
          ForEach(m.availableDocuments) { d in entry(Attachment(d), date: d.filename) }
          ForEach(m.docs) { d in entry(Attachment(d)) }
          ForEach(m.work) { t in entry(Attachment(t)) }
          if !m.demo && m.recordings.isEmpty && m.meetings.isEmpty && m.work.isEmpty && m.docs.isEmpty && m.availableDocuments.isEmpty {
            Text("В проекте пока нет материалов и задач.").foregroundStyle(UI.muted)
          }
        }
      }.frame(height: 290)
    }.padding(20).frame(width: 425)
  }
  func entry(_ a: Attachment, date: String? = nil) -> some View {
    let selected = m.threads[m.current].attachments.contains(a)
    return Button {
      if selected { m.threads[m.current].attachments.removeAll { $0 == a } } else { m.attach(a) }
    } label: {
      HStack {
        Glyph(a.kind.icon)
        Text(a.label).foregroundStyle(UI.muted)
        VStack(alignment: .leading, spacing: 2) {
          Text(a.name).lineLimit(1)
          if let date { Text(date).font(.system(size: 12)).foregroundStyle(UI.muted) }
        }
        Spacer()
        if selected { Glyph("checkmark") }
      }.padding(8).hover(selected)
    }.buttonStyle(.plain)
  }
}
struct ScopeMenu: View {
  @Environment(Layers.self) private var layers
  @Environment(Model.self) var m
  let files: [Attachment]
  var body: some View {
    Popup("Где искать", width: 290) {
      HStack(spacing: 5) {
        Text(
          files.isEmpty
            ? m.scopeName
            : files.count == 1 ? "Только вложение" : "Только вложения · " + String(files.count)
        ).lineLimit(1).truncationMode(.middle)
        Glyph("chevron.down", 10)
      }.padding(5)
    } items: {
      if files.isEmpty {
        MenuTitle("Где искать · " + m.name)
        ForEach(m.connectedIDs.count > 1 && m.linked ? ["Весь проект", "Все проекты", "Только задачи"] : ["Весь проект", "Только задачи"], id: \.self) { v in
          OptionRow("", v, m.scope == v ? "✓" : "") { m.scope = v }
        }
        Rule().padding(.vertical, 5)
        MenuTitle("Только встреча")
        if m.demo {
          OptionRow(
            "waveform", Detail.meeting.title,
            m.scope == "Только встреча" && m.scopeMeeting == nil ? "✓" : ""
          ) {
            m.scopeMeeting = nil
            m.scope = "Только встреча"
          }
        }
        ForEach(m.recordings.prefix(4)) { recording in
          Button {
            layers.dismiss()
            m.attach(Attachment(recording))
          } label: {
            HStack(spacing: 9) {
              Glyph("waveform", 16).foregroundStyle(UI.muted)
              VStack(alignment: .leading, spacing: 2) {
                Text(recording.name).lineLimit(1)
                Text(recording.displayDate).foregroundStyle(UI.muted).font(.system(size: 12))
              }
              Spacer(minLength: 0)
            }.padding(.horizontal, 9).frame(height: 44).hover()
          }
        }
        ForEach(m.meetings.prefix(6)) { t in
          OptionRow(
            "waveform", t.name, m.scope == "Только встреча" && m.scopeMeeting == t.id ? "✓" : ""
          ) {
            m.scopeMeeting = t.id
            m.scope = "Только встреча"
          }
        }
        OptionRow("list.bullet", "Все встречи") { m.meetingsList() }
      } else {
        Text("Поиск ограничен вложениями. Убери их, чтобы снова искать по проекту.").lineSpacing(3)
          .padding(9).foregroundStyle(UI.muted)
        OptionRow("xmark", "Убрать все и искать по проекту") {
          m.threads[m.current].attachments = []
          m.scope = "Весь проект"
        }
      }
    }
  }
}
