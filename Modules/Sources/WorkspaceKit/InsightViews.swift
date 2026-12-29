import SwiftUI

struct InsightQuote: View {
  let item: ProjectInsight.Evidence
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      GlyphLabel(item.source.name, systemImage: item.source.kind.icon)
        .lineLimit(2).truncationMode(.middle).font(.system(size: 13)).foregroundStyle(UI.blue)
      Text(item.fragment).font(.system(size: 14)).lineSpacing(3)
        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading).padding(11)
      .background(UI.faint, in: RoundedRectangle(cornerRadius: 11)).hover(false, 11)
  }
}

struct InboxHeading: View {
  @Environment(Library.self) private var library
  let archived: Bool
  @Binding var deferred: Bool
  let count: Int
  @State private var refreshing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) { heading; Spacer(minLength: 4); controls }
        VStack(alignment: .leading, spacing: 10) { heading; controls }
      }
      if let status = library.inboxFeedback {
        HStack(spacing: 12) {
          Text(status).frame(maxWidth: .infinity, alignment: .leading)
          Icon("xmark", "Скрыть сообщение") { library.inboxFeedback = nil }
        }.font(.system(size: 14)).padding(.horizontal, 12).padding(.vertical, 6)
          .background(UI.faint, in: RoundedRectangle(cornerRadius: 10))
      }
      if !archived, !deferred, library.inboxSettings.suggestions != false {
        let projects = library.projects.filter { $0.allowsAnalysis && ($0.insights?.limited == true || $0.insightError != nil) }
        if !projects.isEmpty {
          Text("Проверены не все материалы · " + projects.prefix(3).map { library.projectLabel($0) }.joined(separator: ", ") +
               ". Учитываю до 12 последних встреч и по 20 документов из проекта и локальных папок.")
            .font(.system(size: 13)).lineSpacing(3).foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var heading: some View {
    Text(archived ? "Архив" : deferred ? "Отложенные" : "Сообщения от Голоса")
      .font(.system(size: 23, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var controls: some View {
    if !archived {
      HStack(spacing: 8) {
        if deferred || count > 0 {
          Button(deferred ? "Во входящие" : "Отложенные · \(count)") { deferred.toggle() }.buttonStyle(Pill())
        }
        if !deferred, library.inboxSettings.suggestions != false, library.projects.contains(where: { !$0.demo }) {
          if refreshing || library.projects.contains(where: { $0.scanningInsights }) {
            ProgressView().controlSize(.small).frame(width: 28, height: 28).accessibilityLabel("Проверяю проекты")
          } else {
            Icon("arrow.clockwise", "Проверить поручения и расхождения") {
              refreshing = true
              Task {
                await library.refreshInsights(force: true)
                refreshing = false
                library.inboxFeedback = library.projects.contains(where: { $0.insightError != nil })
                  ? "Не все проекты доступны. Проверь источники и повтори проверку." : "Предложения обновлены"
              }
            }.accessibilityIdentifier("inbox.refresh")
          }
        }
      }
    }
  }
}

struct InsightButtons: View {
  @Environment(Library.self) private var library
  let row: ProjectInsight
  let owner: Model
  let archived: Bool
  @State private var saving = false

  private var id: InboxID { .insight(project: row.project, key: row.id) }
  private var action: String {
    switch row.kind {
    case .missing: "Создать задачу"
    case .conflict: "Проверено"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(row.evidence.indices, id: \.self) { i in
        let item = row.evidence[i]
        Button {
          guard owner.insights?.matches(owner) == true, owner.canCite([item.source]) else {
            library.inboxFeedback = InsightProblem.stale.localizedDescription
            return
          }
          library.inboxSettings.read.insert(id)
          library.visit(owner) { owner.view(item.source) }
        } label: {
          InsightQuote(item: item)
        }.buttonStyle(Press()).accessibilityIdentifier("inbox.source.\(i)")
      }
      if !archived {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) { actions; later }
          VStack(alignment: .leading, spacing: 8) { actions; later }
        }.disabled(saving).padding(.top, 4)
      } else if library.inboxSettings.declined?.contains(id) == true {
        Text("Отклонено").font(.system(size: 13)).foregroundStyle(UI.muted)
      }
    }
  }
  private var actions: some View {
    HStack(spacing: 8) {
      Button(saving ? "Проверяю…" : action) {
        saving = true
        Task {
          defer { saving = false }
          do {
            if let number = try await library.confirmInsight(row) {
              library.inboxFeedback = "Создана задача T-\(number) · " + library.projectLabel(owner)
            } else { library.inboxFeedback = "Расхождение отмечено как проверенное. Источники сохранены без изменений." }
          } catch {
            library.inboxFeedback = (error as? InsightProblem ?? .unreadable).localizedDescription
          }
        }
      }.buttonStyle(Pill(primary: true)).accessibilityIdentifier("inbox.confirm")
      Button("Обсудить") {
        saving = true
        Task {
          defer { saving = false }
          do { try await library.discussInsight(row) }
          catch { library.inboxFeedback = InsightProblem.stale.localizedDescription }
        }
      }.buttonStyle(Pill()).accessibilityIdentifier("inbox.discuss")
    }.fixedSize()
  }

  private var later: some View {
    HStack(spacing: 8) {
      Button("Отложить до завтра") {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86400)
        library.snooze(id, until: tomorrow)
      }.buttonStyle(Pill()).tip("Отложить до завтра в это же время").accessibilityIdentifier("inbox.defer")
      Button("Отклонить") { library.decline(id) }.buttonStyle(Pill()).accessibilityIdentifier("inbox.decline")
    }.fixedSize()
  }
}
