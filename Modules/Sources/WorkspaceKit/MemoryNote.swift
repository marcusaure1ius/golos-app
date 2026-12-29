import SwiftUI

/// One source per note. The library validates the content again when saving.
/// We never persist a copy of the full transcript in the conversation.
@MainActor @Observable
final class MemoryNoteDraft: Identifiable {
  struct Choice {
    let source: WorkspaceMemory.Source
    let label: String
  }
  struct Edit {
    var text: String
    var kind: WorkspaceMemory.Kind
  }

  let id = UUID()
  let projectID: UUID
  private(set) var choices: [Choice]
  private(set) var index = 0
  private var edits = [WorkspaceMemory.Source: Edit]()
  private var request = UUID()
  var agentReview: AgentReview?
  private(set) var preview: WorkspaceMemory.Preview?
  private(set) var saving = false
  private(set) var result: WorkspaceMemory.Result?
  private(set) var error: String?
  var text = ""
  var kind: WorkspaceMemory.Kind = .decision

  fileprivate init(projectID: UUID, choices: [Choice]) {
    self.projectID = projectID
    self.choices = choices
  }

  var canSave: Bool {
    preview != nil && result == nil && !saving && !text.clean.isEmpty
      && text.clean.count <= 4000 && !text.contains("\0")
      && [.decision, .agreement, .promise, .risk, .openQuestion].contains(kind)
  }

  func select(_ target: Int) {
    guard choices.indices.contains(target), index != target, !saving, result == nil else { return }
    if preview != nil { edits[choices[index].source] = Edit(text: text, kind: kind) }
    request = UUID()
    preview = nil
    error = nil
    index = target
  }

  private func isCurrent(in m: Model) -> Bool {
    m.memoryNote === self && m.linked && !m.demo && m.uid == projectID
  }

  func load(in m: Model) async {
    guard preview == nil, result == nil, !saving else { return }
    guard isCurrent(in: m), let prepare = m.knowledge?.memory?.prepare
    else { error = "Проект больше недоступен."; return }
    let ticket = UUID()
    request = ticket
    do {
      let value = try await prepare(projectID, choices[index].source)
      guard request == ticket, !Task.isCancelled else { return }
      guard isCurrent(in: m) else { error = "Проект больше недоступен."; return }
      error = nil
      preview = value
      if value.fragments.count > 1,
         case let .recording(id, start, digest, nil) = choices[index].source {
        let label = choices[index].label
        let pages = value.fragments.enumerated().map { number, fragment in
          Choice(source: .recording(id: id, start: start, lineDigest: digest, fragment: fragment),
                 label: "\(label) · часть \(number + 1) из \(value.fragments.count)")
        }
        choices.replaceSubrange(index...index, with: pages)
      }
      text = edits[choices[index].source]?.text ?? value.text
      kind = edits[choices[index].source]?.kind ?? .decision
    } catch {
      guard request == ticket, !Task.isCancelled else { return }
      self.error = "Не удалось открыть исходный фрагмент. Проверь версию и доступ к материалу."
    }
  }

  func save(in m: Model) async {
    guard canSave, let preview else { return }
    guard isCurrent(in: m) else { error = "Проект больше недоступен."; return }
    saving = true
    error = nil
    defer { saving = false }
    do {
      if let agentReview {
        try await agentReview.validate(m)
        guard isCurrent(in: m) else { throw AgentFailure.stale }
      }
      result = try await preview.commit(kind, text.clean)
      if let agentReview, let (i, j) = m.position(of: agentReview.id) {
        agentReview.finishMessage(&m.threads[i].messages[j])
        m.threads[i].messages[j].detail = result == .saved ? "Запись сохранена в памяти проекта." : "Запись уже есть в памяти проекта."
        m.agentReviews[agentReview.id] = nil
      }
    } catch let failure as AgentFailure {
      agentReview?.failed = failure.localizedDescription
      self.error = failure.localizedDescription
    } catch {
      self.error = "Не удалось сохранить запись. Проверь, что источник доступен и не изменился."
    }
  }
}

extension Model {
  func noteChoices(in links: [Attachment]) -> [MemoryNoteDraft.Choice] {
    guard linked, !demo, knowledge?.memory?.prepare != nil else { return [] }
    var unique = Set<WorkspaceMemory.Source>()
    var recordingIDs: Set<String>?
    return links.compactMap { link in
      guard link.ownerID == nil || link.ownerID == uid,
            let key = link.segmentKey, !key.isEmpty else { return nil }
      let source: WorkspaceMemory.Source
      if let file = link.document {
        guard availableDocuments.contains(where: { $0.id == file.id && $0.version == file.version })
        else { return nil }
        source = .document(file, fragment: key)
      } else if let recording = link.recordingID, let digest = link.recordingDigest, !digest.isEmpty {
        let parts = key.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Double(parts[0]), start.isFinite, start >= 0,
              let ordinal = Int(parts[1]), ordinal >= 0 else { return nil }
        if recordingIDs == nil { recordingIDs = Set(recordingSource.list(uid).map(\.id)) }
        guard recordingIDs?.contains(recording) == true else { return nil }
        source = .recording(id: recording, start: start, lineDigest: digest, fragment: link.recordingFragment)
      } else { return nil }
      guard unique.insert(source).inserted else { return nil }
      return .init(source: source, label: link.name)
    }
  }

  func beginNote(_ links: [Attachment], review: AgentReview? = nil) {
    guard !modal else { return }
    let options = noteChoices(in: links)
    guard !options.isEmpty else {
      review?.failed = AgentFailure.stale.errorDescription
      return
    }
    memoryNote = MemoryNoteDraft(projectID: uid, choices: options)
    memoryNote?.agentReview = review
  }
}

struct MemoryNoteForm: View {
  @Environment(Model.self) private var m
  @Bindable var note: MemoryNoteDraft
  @FocusState private var editing: Bool
  private let kinds: [WorkspaceMemory.Kind] = [.decision, .agreement, .promise, .risk, .openQuestion]

  var body: some View {
    FormCard(title: title, cancel: { m.dismissModal() }) {
      GlyphLabel(m.name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
        .font(.system(size: 13.5)).foregroundStyle(UI.muted)
      if let result = note.result {
        completed(result)
      } else {
        sources
        if note.preview != nil {
          editor
        } else if note.error == nil {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Проверяю источник…").foregroundStyle(UI.muted)
          }.frame(height: 40)
        }
        if let error = note.error {
          Text(error).font(.system(size: 13)).foregroundStyle(UI.danger)
            .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("memory.note.error")
        }
        HStack(spacing: 12) {
          if note.text.clean.count > 4000 {
            Text("Сократи запись до 4000 символов.").foregroundStyle(UI.danger)
          } else if note.preview != nil && note.text.clean.isEmpty {
            Text("Добавь текст записи.").foregroundStyle(UI.muted)
          } else {
            Text("Вместе с записью сохранится ссылка.").foregroundStyle(UI.muted)
          }
          Spacer(minLength: 0)
          Button(note.saving ? "Сохраняю…" : "Сохранить") {
            Task { await note.save(in: m) }
          }.buttonStyle(Pill(primary: true)).disabled(!note.canSave)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityIdentifier("memory.note.save")
        }.font(.system(size: 13))
      }
    }.disabled(note.saving)
      .task(id: note.index) { await note.load(in: m) }
  }

  private var title: String {
    switch note.result {
    case .saved: "Запись сохранена"
    case .alreadyInHistory: "Запись уже есть в истории"
    case nil: "Сохранить в памяти проекта"
    }
  }

  private var sources: some View {
    VStack(alignment: .leading, spacing: 8) {
      if note.choices.count > 1 {
        HStack(spacing: 12) {
          Text("Источник").fontWeight(.medium)
          ScrollView(.horizontal) {
            LazyHStack(spacing: 4) {
              ForEach(note.choices.indices, id: \.self) { i in
                Button { note.select(i) } label: {
                  Text("\(i + 1)").font(.system(size: 13.5, weight: i == note.index ? .semibold : .regular))
                    .frame(width: 30, height: 28).hover(note.index == i)
                }.accessibilityLabel("Источник \(i + 1) · \(note.choices[i].label)")
                  .accessibilityAddTraits(i == note.index ? .isSelected : [])
                  .tip(note.choices[i].label)
              }
            }
          }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }.frame(height: 32)
      }
      VStack(alignment: .leading, spacing: 7) {
        Text(note.choices[note.index].label).font(.system(size: 13, weight: .medium))
          .foregroundStyle(UI.muted).lineLimit(1).truncationMode(.middle)
        if let preview = note.preview {
          ScrollView {
            Text(preview.text).textSelection(.enabled).font(.system(size: 13.5))
              .lineSpacing(3).padding(.trailing, 10).frame(maxWidth: .infinity, alignment: .leading)
          }.scrollBounceBehavior(.basedOnSize).frame(maxHeight: 76).fixedSize(horizontal: false, vertical: true)
            .id(note.index)
        }
      }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(UI.faint, in: RoundedRectangle(cornerRadius: 11))
    }
  }

  private var editor: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 4) {
        ForEach(kinds, id: \.self) { kind in
          Button { note.kind = kind } label: {
            Text(kind.label).font(.system(size: 13.5, weight: kind == note.kind ? .medium : .regular))
              .lineLimit(1).padding(.horizontal, 10).frame(height: 30).hover(kind == note.kind)
          }.accessibilityAddTraits(kind == note.kind ? .isSelected : [])
        }
      }
      TextField("Что запомнить", text: $note.text, axis: .vertical)
        .focused($editing).lineLimit(2...5).entry(editing)
        .accessibilityLabel("Текст записи").accessibilityIdentifier("memory.note.text")
    }
  }

  @ViewBuilder private func completed(_ result: WorkspaceMemory.Result) -> some View {
    Text(result == .saved ? "Теперь можно спросить в чате «Что в памяти проекта?» и перейти к источнику."
         : "Повторное сохранение не меняет историю. Проверь запись и её текущий статус.")
      .font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
    HStack {
      Button("Открыть память") {
        m.dismissModal()
        if m.uid == note.projectID && m.linked { m.browse(.memory(note.projectID)) }
      }.buttonStyle(Pill()).accessibilityIdentifier("memory.note.open")
      Spacer()
      Button("Готово") { m.dismissModal() }.buttonStyle(Pill(primary: true)).keyboardShortcut(.defaultAction)
    }
  }
}
