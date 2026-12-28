import SwiftUI

struct AnswerOptions: View {
  @Environment(Model.self) private var model

  var body: some View {
    Popup("Как ответить", width: 252) {
      HStack(spacing: 5) {
        if model.knowledge?.generation != nil, !model.demo {
          Text(model.replyMode.title)
          if model.length == "Кратко" { Text("· Кратко").foregroundStyle(UI.muted) }
        } else {
          Text("Ответ").foregroundStyle(UI.muted)
          Text(model.length)
        }
        Glyph("chevron.down", 10)
      }.lineLimit(1).padding(5)
    } items: {
      if model.knowledge?.generation != nil, !model.demo {
        choice(.local, "laptopcomputer", "Поиск на Mac")
        Rule().padding(.vertical, 5)
        if model.draftIssue(for: .sources) == nil || model.draftIssue(for: .direct) == nil || model.draftIssue(for: .agent) == nil {
          MenuTitle("Модель · с подтверждением")
          if model.draftIssue(for: .agent) == nil {
            choice(.agent, "sparkles", "Агент проекта")
          }
          if model.draftIssue(for: .sources) == nil {
            choice(.sources, "books.vertical", "По материалам")
          }
          if model.draftIssue(for: .direct) == nil {
            choice(.direct, "bubble.left", "Только мой вопрос")
          } else {
            hint("Убери вложения, чтобы отправить только вопрос.")
          }
        } else {
          hint("С этими вложениями доступен только поиск на Mac.")
        }
        Rule().padding(.vertical, 5)
      }
      MenuTitle("Длина ответа")
      ForEach(["Обычно", "Кратко"], id: \.self) { value in
        OptionRow("", value, model.length == value ? "✓" : "") { model.length = value }
      }
    }
  }

  private func hint(_ text: String) -> some View {
    Text(text).font(.system(size: 12.5)).foregroundStyle(UI.muted)
      .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 4)
  }

  private func choice(_ mode: ReplyMode, _ icon: String, _ label: String) -> some View {
    OptionRow(icon, label, model.replyMode == mode ? "✓" : "") { model.replyMode = mode }
  }
}

/// Confirmation lives with the exact conversation turn. Switching to another
/// thread cannot move the checkboxes or authorize its request.
struct GenerationCard: View {
  @Environment(Model.self) private var model
  let id: UUID
  let preview: WorkspaceGeneration.Preview
  let expandedInChat: () -> Void
  @State private var approvals: Set<UUID> = []
  @State private var expanded = false
  @State private var showPermissions = false
  @Environment(\.recordContent) private var records

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Glyph("lock", 17)
        Text(preview.blocked ? "Отправка запрещена" : "Проверь перед отправкой")
          .font(.system(size: 15, weight: .semibold))
        Spacer()
        Icon("xmark", "Отменить отправку", 12) { model.stopReply(id) }
      }
      Text(preview.provider).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
      Text(preview.summary).font(.system(size: 13)).foregroundStyle(UI.muted)
        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
      if !preview.snippets.isEmpty {
        Button {
          withAnimation(.easeInOut(duration: 0.14), completionCriteria: .removed) {
            expanded.toggle()
          } completion: {
            if expanded { expandedInChat() }
          }
        } label: {
          HStack {
            Glyph("doc.text", 15)
            Text("Фрагменты · \(preview.snippets.count)")
            Spacer()
            Glyph("chevron.down", 12).rotationEffect(.degrees(expanded ? 180 : 0))
          }.padding(8).contentShape(Rectangle()).hover(expanded)
        }.accessibilityLabel(expanded ? "Скрыть фрагменты" : "Показать фрагменты")
        if expanded {
          ForEach(preview.snippets) { snippet in
            VStack(alignment: .leading, spacing: 5) {
              Text(verbatim: "[\(snippet.id)] " + snippet.title).fontWeight(.medium)
              Text(verbatim: snippet.details).foregroundStyle(UI.muted).font(.system(size: 12.5))
              Text(verbatim: snippet.body).font(.system(size: 14)).lineSpacing(4)
            }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      Rule()
      ForEach(preview.owners) { owner in ownerRow(owner) }
      if preview.blocked {
        Text("Один или несколько проектов разрешают только локальную обработку. Ничего не отправлено.")
          .foregroundStyle(UI.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        HStack {
          if let render = records.render {
            Button("Разрешения проектов") { showPermissions = true }.foregroundStyle(UI.blue)
              .sheet(isPresented: $showPermissions, onDismiss: { model.reprepare(id, local: false) }) {
                render(preview.permissionRoute(current: model.uid)).buttonStyle(.automatic)
              }
          }
          Spacer()
          Button("Проверить снова") { model.reprepare(id, local: false) }.foregroundStyle(UI.blue)
        }
      }
      HStack(spacing: 8) {
        Button(model.threads[model.current].messages.first(where: { $0.id == id })?.mode == .direct ? "Вернуть в чат" : "Искать на Mac") {
          model.reprepare(id, local: true)
        }.buttonStyle(Pill())
        if !preview.blocked {
          Spacer(minLength: 0)
          Button("Отправить") { model.confirmGeneration(id, previewID: preview.id, approved: approvals) }
            .accessibilityLabel(preview.provider.hasPrefix("OpenRouter ·") ? "Отправить в OpenRouter" : "Отправить на выбранный сервер")
            .buttonStyle(Pill(primary: true)).disabled(approvals != preview.required)
        }
      }
    }
    .font(.system(size: 13.5)).padding(15).frame(maxWidth: .infinity, alignment: .leading)
    .background(UI.paper, in: RoundedRectangle(cornerRadius: 16))
    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(UI.line))
    .padding(.top, 16)
  }

  @ViewBuilder private func ownerRow(_ owner: WorkspaceGeneration.Owner) -> some View {
    if owner.policy == .ask, !preview.blocked {
      let selected = approvals.contains(owner.id)
      Button {
        if selected { approvals.remove(owner.id) } else { approvals.insert(owner.id) }
      } label: {
        HStack(spacing: 9) {
          RoundedRectangle(cornerRadius: 5).strokeBorder(selected ? Color.primary : UI.muted, lineWidth: 1.1)
            .background(selected ? Color.primary : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay { if selected { Glyph("checkmark", 13).foregroundStyle(UI.paper) } }
            .frame(width: 17, height: 17)
          Text("Разрешить один раз · " + owner.name).multilineTextAlignment(.leading)
          Spacer(minLength: 0)
        }.padding(.vertical, 5).contentShape(Rectangle()).hover()
      }.accessibilityLabel("Разрешить один раз для проекта " + owner.name)
        .accessibilityValue(selected ? "Выбрано" : "Не выбрано")
    } else {
      HStack(alignment: .firstTextBaseline) {
        Text(verbatim: owner.name)
        Spacer(minLength: 8)
        Text(owner.policy == .allowed ? "Разрешено" : owner.policy == .ask ? "Разовое согласие" : "Только на Mac")
          .foregroundStyle(UI.muted)
      }
    }
  }
}

struct GenerationHint: View {
  @Environment(Model.self) private var model
  var body: some View {
    HStack(spacing: 7) {
      Glyph("lock", 14)
      Text(hint)
        .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      Icon("xmark", "Вернуться к поиску на Mac", 11) { model.replyMode = .local }
    }.foregroundStyle(UI.muted).padding(.leading, 4)
  }

  private var hint: String {
    switch model.replyMode {
    case .agent: "Модель получит вопрос и выберет действия. Изменения нужно подтвердить."
    case .direct: "Только вопрос. Перед отправкой попрошу подтверждение."
    default: "Сначала покажу фрагменты документов и записей."
    }
  }
}
