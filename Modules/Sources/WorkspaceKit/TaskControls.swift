import SwiftUI

struct AssigneeMenu: View {
  @Environment(Model.self) var m
  let target: TaskTarget

  var body: some View {
    let name = m.person(for: target)
    Popup("Исполнитель", width: 242) {
      HStack(spacing: 6) {
        if name != "Без исполнителя", target != .draft {
          Text(name.split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased())
            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white).frame(width: 18, height: 18)
            .background(Color(red: 0.33, green: 0.47, blue: 0.59), in: Circle())
        } else { Glyph("person", 14).foregroundStyle(UI.muted) }
        Text(name).lineLimit(1)
        Glyph("chevron.down", 11).foregroundStyle(UI.muted)
      }.padding(.horizontal, 6).frame(height: 29)
    } items: {
      MenuTitle("Исполнитель")
      let people = m.assignees
      ScrollView {
        VStack(spacing: 1) {
          ForEach(people, id: \.self) { value in
            OptionRow("", value, value == name ? "✓" : "") { m.assign(value, to: target) }
          }
        }
      }.frame(height: CGFloat(min(people.count, 7)) * 31).scrollDisabled(people.count <= 7)
      Rule().padding(.vertical, 5)
      OptionRow("plus", "Указать имя…") { m.assigneeEditor = target }
    }.accessibilityValue(name)
  }
}

struct AssigneeForm: View {
  @Environment(Model.self) var m
  let target: TaskTarget
  @FocusState private var editing: Bool
  @State private var input = ""
  var body: some View {
    FormCard(title: "Исполнитель", cancel: { m.assigneeEditor = nil }) {
      TextField("Имя или фамилия", text: $input).focused($editing).entry()
      Text(input.clean.count > 80 ? "Укажи имя до 80 символов." : "Имя останется в проекте. Голос никому не отправит уведомление.")
        .font(.system(size: 13)).foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Сохранить") {
          m.assign(input, to: target)
          m.assigneeEditor = nil
        }.buttonStyle(Pill(primary: true)).disabled(input.clean.isEmpty || input.clean.count > 80)
          .keyboardShortcut(.defaultAction)
      }
    }.task { editing = true }
  }
}

struct DeadlineMenu: View {
  @Environment(Model.self) var m
  let target: TaskTarget
  var body: some View {
    let due = m.due(for: target)
    Popup("Срок") {
      HStack(spacing: 6) {
        if target == .draft { Glyph("calendar", 14).foregroundStyle(UI.muted) }
        Text(target == .draft ? TaskDeadline.label(due) : due).lineLimit(1)
        Glyph("chevron.down", 11).foregroundStyle(UI.muted)
      }.padding(.horizontal, 6).frame(height: 29)
    } items: {
      MenuTitle("Срок")
      let current = TaskDeadline.shortcuts.first { TaskDeadline.freeze($0) == due }
      ForEach(TaskDeadline.shortcuts, id: \.self) { choice in
        OptionRow("", choice, current == choice ? "✓" : "") { m.setDue(choice, for: target) }
      }
      Rule().padding(.vertical, 5)
      OptionRow("calendar", "Выбрать дату…", current == nil ? "✓" : "") { m.dateEditor = target }
    }.accessibilityValue(due)
  }
}

struct NewTaskForm: View {
  @Environment(Model.self) var m
  @FocusState private var adding: Bool
  var body: some View {
    @Bindable var m = m
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        TextField("Название задачи", text: $m.draftTask, axis: .vertical).focused($adding)
          .textFieldStyle(.plain).font(.system(size: 15, weight: .medium)).lineLimit(1...4)
          .onKeyPress(.return) {
            if m.validTask { m.create() }
            return .handled
          }
          .task {
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            if m.adding && m.pane == .tasks && !m.search && !m.modal { adding = true }
          }
        Icon("xmark", "Отменить", 12) { m.cancelTask() }.foregroundStyle(UI.muted)
      }
      if !m.validTask {
        Text("Введи название, чтобы создать задачу.").font(.system(size: 13)).foregroundStyle(UI.muted)
      }
      TextField("Описание (необязательно)", text: $m.fromAnswer, axis: .vertical)
        .font(.system(size: 14)).lineSpacing(4).lineLimit(1...7).textFieldStyle(.plain)
        .accessibilityLabel("Описание задачи")
      if !m.links.isEmpty {
        ForEach(m.links, id: \.self) { link in
          HStack {
            GlyphLabel(link.name, systemImage: link.kind.icon).lineLimit(1)
            Spacer()
            Icon("xmark", "Убрать материал", 11) { m.links.removeAll { $0 == link } }
          }.foregroundStyle(UI.muted).font(.system(size: 13))
        }
      }
      if let fields = m.taskDraft.offer {
        Button {
          m.taskDraft.apply(fields)
        } label: {
          Text("Подставить · \(fields.person) · \(fields.due)")
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).padding(.vertical, 5)
        }.buttonStyle(Pill()).tip(fields.relative
          ? "Ближайшая дата на момент создания черновика. Проверь её по источнику."
          : "Заполнить исполнителя и срок из цитаты")
      }
      if let duplicate = m.similar {
        Button {
          m.view(Attachment(duplicate))
        } label: {
          GlyphLabel("Похожая задача · " + duplicate.code + " " + duplicate.name, systemImage: "checkmark.circle")
            .multilineTextAlignment(.leading)
        }.font(.system(size: 13)).foregroundStyle(UI.blue)
      }
      Rule()
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 5) {
          fields.fixedSize()
          Spacer(minLength: 0)
          create
        }
        VStack(alignment: .trailing, spacing: 8) {
          fields
          create
        }
      }
    }.padding(14).background(UI.paper, in: RoundedRectangle(cornerRadius: 15))
      .overlay(RoundedRectangle(cornerRadius: 15).stroke(adding ? UI.blue : UI.line))
  }
  private var fields: some View {
    HStack(spacing: 4) {
      AssigneeMenu(target: .draft)
      DeadlineMenu(target: .draft).layoutPriority(1)
      Spacer(minLength: 0)
    }.font(.system(size: 13))
  }
  private var create: some View {
    Button("Создать") { m.create() }.buttonStyle(Pill(primary: true)).disabled(!m.validTask)
  }
}

struct ProposalAction: View {
  @Environment(Model.self) var m
  let message: Conversation.Exchange
  var quick = false
  var reveal: () -> Void = {}
  var body: some View {
    if let task = m.taskFrom(message.id) {
      Button("Открыть задачу · \(task.code)") { reveal(); m.view(Attachment(task)) }.buttonStyle(Pill())
    } else if m.adding && m.taskDraft.origin == message.id && m.pane == .tasks && m.right && !quick {
      Text("Можно изменить перед созданием").font(.system(size: 13)).foregroundStyle(UI.muted)
    } else {
      Button("Проверить задачу") { reveal(); m.reviewProposal(message) }.buttonStyle(Pill())
    }
  }
}
