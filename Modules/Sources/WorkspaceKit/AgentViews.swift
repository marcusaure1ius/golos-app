import SwiftUI

struct AgentProgressView: View {
  @Environment(Model.self) private var model
  let id: UUID
  let progress: AgentProgress

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 9) {
        ProgressView().controlSize(.small)
        Text(progress.label).foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
        if progress.total > 1 {
          Text("\(progress.tools.count)/\(progress.total)").font(.system(size: 12.5))
            .monospacedDigit().foregroundStyle(UI.muted)
        }
        Spacer(minLength: 0)
        Button("Остановить") { model.stopReply(id) }.buttonStyle(Pill()).fixedSize()
      }.font(.system(size: 13.5))
      if !progress.partial.isEmpty { MarkdownAnswer(text: progress.partial) }
    }.padding(.top, 16).accessibilityIdentifier("agent.progress")
  }
}

struct AgentHistory: View {
  let tools: [AgentTool]
  @State private var expanded = false
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button {
        withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
      } label: {
        HStack(spacing: 6) {
          Glyph("list.bullet", 14)
          Text("Шаги агента · \(tools.count)")
          Glyph("chevron.down", 10).rotationEffect(.degrees(expanded ? 180 : 0))
        }.padding(.vertical, 5).padding(.horizontal, 7).contentShape(Rectangle()).hover(expanded)
      }.padding(.leading, -7).accessibilityValue(expanded ? "Развёрнуто" : "Свёрнуто")
      if expanded {
        ForEach(Array(tools.enumerated()), id: \.offset) { index, tool in
          Text("\(index + 1). \(tool.label)").padding(.leading, 7)
        }
      }
    }.font(.system(size: 13)).foregroundStyle(UI.muted).padding(.top, 10)
  }
}

struct AgentActions: View {
  @Environment(Model.self) private var model
  let message: Conversation.Exchange

  var body: some View {
    if let saved = message.agentSavedTasks {
      VStack(alignment: .leading, spacing: 6) {
        Text("Сохранено в проекте · \(saved.count)").font(.system(size: 13)).foregroundStyle(UI.muted)
        ForEach(saved, id: \.self) { id in
          if let work = model.work.first(where: { $0.id == id }) {
            Button { model.view(Attachment(work)) } label: {
              GlyphLabel(work.code + "  " + work.name, systemImage: work.stage.icon)
                .multilineTextAlignment(.leading).padding(.vertical, 4)
            }.foregroundStyle(UI.blue)
          } else { Text("Задача удалена").font(.system(size: 13)).foregroundStyle(UI.muted) }
        }
      }
    } else if let review = model.agentReviews[message.id] {
      AgentReviewCard(review: review)
    } else {
      VStack(alignment: .leading, spacing: 8) {
        Text("Срок действия предложения истёк. Повтори запрос, чтобы проверить актуальные данные.")
          .foregroundStyle(UI.muted)
        Button("Вернуть в поле ввода") { model.restoreQuestion(message.id) }.buttonStyle(Pill())
      }.font(.system(size: 13.5))
    }
  }
}

private struct AgentReviewCard: View {
  @Environment(Model.self) private var model
  @Bindable var review: AgentReview
  private var note: Bool { !review.memoryLinks.isEmpty }

  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack {
        Glyph("folder", 15)
        Text(verbatim: review.name).lineLimit(1).truncationMode(.middle)
        Spacer()
        Text(note ? "Память проекта" : "Черновик").foregroundStyle(UI.muted).fixedSize()
      }.font(.system(size: 13.5, weight: .medium))
      ForEach($review.edits) { $item in
        Rule()
        AgentEditView(edit: $item, reviewID: review.id, multiple: review.edits.count > 1)
      }
      if let failed = review.failed {
        Text(failed).foregroundStyle(UI.danger)
      } else if review.duplicate {
        Text("В проекте или в плане уже есть задача с таким названием. Измени название или убери её из плана.")
          .foregroundStyle(UI.danger)
      } else if !note && !review.canApply && !review.saving {
        Text(review.selected.isEmpty ? "Выбери хотя бы одну задачу." :
             "Проверь название, срок и исполнителя. Для существующей задачи нужно изменить хотя бы одно поле.")
          .foregroundStyle(UI.muted)
      }
      HStack(spacing: 8) {
        Button("Отмена") { review.cancel(in: model) }.buttonStyle(Pill())
        Spacer()
        if review.failed != nil {
          Button("Повторить запрос") {
            review.cancel(in: model)
            model.restoreQuestion(review.id)
          }.buttonStyle(Pill(primary: true))
        } else if note {
          Button("Проверить запись") { model.beginNote(review.memoryLinks, review: review) }
            .buttonStyle(Pill(primary: true))
        } else {
          Button(review.saving ? "Сохраняю…" : confirmLabel) {
            Task { await review.apply(to: model) }
          }.buttonStyle(Pill(primary: true)).disabled(!review.canApply)
            .accessibilityIdentifier("agent.apply")
        }
      }
    }
    .font(.system(size: 13.5)).padding(15).frame(maxWidth: .infinity, alignment: .leading)
    .background(UI.paper, in: RoundedRectangle(cornerRadius: 16))
    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(UI.line))
    // macOS propagates an identifier on this stack to every nested control.
    .disabled(review.saving)
  }

  private var confirmLabel: String {
    if review.edits.count > 1 { return "Создать задачи · \(review.selected.count)" }
    return review.edits.first?.before == nil ? "Создать задачу" : "Сохранить изменения"
  }
}

private struct AgentEditView: View {
  @Environment(Model.self) private var model
  @Binding var edit: AgentEdit
  let reviewID: UUID
  let multiple: Bool
  private var target: TaskTarget { .agent(reviewID, edit.id) }
  @FocusState private var focus: Field?
  enum Field { case title, note }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let task = edit.before {
        Text("Сейчас · \(task.code)").fontWeight(.medium)
        Text(verbatim: [task.name, task.stage.rawValue, task.who, task.due, task.note].filter { !$0.isEmpty }.joined(separator: " · "))
          .lineLimit(6).foregroundStyle(UI.muted)
        Text("После сохранения").fontWeight(.medium)
      }
      HStack(spacing: 9) {
        if multiple {
          Toggle("Включить в план", isOn: $edit.selected).labelsHidden().toggleStyle(.checkbox)
            .accessibilityLabel("Включить задачу «\(edit.draft.title)»")
        }
        TextField("Название задачи", text: $edit.draft.title, axis: .vertical)
          .lineLimit(1...5).focused($focus, equals: .title).entry(focus == .title)
          .accessibilityIdentifier("agent.title")
      }
      if edit.selected {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 6) { fields }.fixedSize(horizontal: true, vertical: false)
          VStack(alignment: .leading, spacing: 4) { fields }
        }
        TextField("Описание", text: $edit.draft.note, axis: .vertical)
          .lineLimit(1...6).focused($focus, equals: .note).entry(focus == .note)
        ForEach(Array(edit.draft.links.enumerated()), id: \.offset) { _, link in
          Button { model.view(link) } label: {
            GlyphLabel(link.name, systemImage: link.kind.icon).multilineTextAlignment(.leading)
          }.foregroundStyle(UI.blue)
        }
      }
    }
  }

  @ViewBuilder private var fields: some View {
    WorkspaceChoice("Статус", selection: $edit.stage, choices: Stage.allCases, width: 170) { $0.rawValue }
    AssigneeMenu(target: target)
    DeadlineMenu(target: target)
  }
}
