import SwiftUI

struct AutomationResult: View {
  @Environment(Library.self) private var library
  let owner: Model
  let run: AutomationRun
  @State private var offers = [AutomationOffer]()
  @State private var error: String?
  @State private var failedOffer: String?
  @State private var saving = false
  @State private var checking = false
  @State private var reload = 0

  private struct Request: Equatable {
    let run: AutomationRun
    let version: UUID?
    let reload: Int
  }

  private var paused: Bool { owner.automation.rule(run.kind)?.mode == .paused }
  private var status: String {
    guard run.state == .review else { return run.state.label }
    if paused { return "На паузе" }
    if error != nil && failedOffer == nil { return "Не удалось проверить источники" }
    if checking { return "Проверяю источники…" }
    if visibleOffers.isEmpty { return "Нет доступных предложений" }
    return run.state.label
  }

  var body: some View {
    VStack(alignment: .leading, spacing: error != nil && run.delivered ? 13 : 16) {
      HStack(spacing: 18) {
        if owner.runOrigin != nil {
          Button { library.returnFromInboxRun(owner) } label: {
            GlyphLabel("Ко входящим", systemImage: "arrow.left").padding(6).hover().padding(.leading, -6)
          }.accessibilityIdentifier("automation.backToInbox")
        }
        Button { owner.selectedRun = nil } label: {
          GlyphLabel("К сценариям", systemImage: owner.runOrigin == nil ? "arrow.left" : "checklist")
            .padding(6).hover().padding(.leading, -6)
        }
      }.buttonStyle(Press())
      Rule()
      Text(run.kind.title).font(.system(size: 19, weight: .semibold))
      Text(run.time + " · " + status).foregroundStyle(UI.muted)
      if !paused, let key = run.meeting, let name = InsightScan.Inputs(owner).title(for: key) {
        Text(name).fontWeight(.medium).lineLimit(2)
      }
      if let error, failedOffer == nil || !visibleOffers.contains(where: { $0.id == failedOffer }) {
        Text(error).foregroundStyle(UI.danger)
      }
      if run.report != nil, run.delivered, run.reason == nil {
        Text(run.resultSummary).font(.system(size: 15, weight: .medium))
          .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
      }
      if run.state == .review { review }
      if let reason = run.reason { Text(reason.label).foregroundStyle(UI.muted) }
      if !run.receipts.isEmpty {
        Text("Решения").font(.system(size: 16, weight: .semibold))
        ForEach(run.receipts, id: \.choice) { receipt in
          HStack(spacing: 12) {
            if let index = run.report?.choices.firstIndex(of: receipt.choice) {
              Text("№\(index + 1)").monospacedDigit().foregroundStyle(UI.muted)
            }
            Text(receipt.date.formatted(.dateTime.locale(Locale(identifier: "ru_RU")).day().month().hour().minute()))
              .foregroundStyle(UI.muted)
            if let id = receipt.created {
              if let task = owner.work.first(where: { $0.id == id }) {
                Button("Создана задача \(task.code)") {
                  library.openRunTask(task, from: owner, run: run.id)
                }.foregroundStyle(UI.blue)
              } else { Text("Созданная задача больше недоступна") }
            } else { Text(receipt.approved ? "Расхождение проверено" : "Предложение пропущено") }
          }.font(.system(size: 14))
        }
      }
      if run.stops.count > (run.reason == nil ? 0 : 1) {
        let past = run.reason == nil ? run.stops[...] : run.stops.dropLast()
        Text("Ранее · " + past.map(\.label).joined(separator: " ")).foregroundStyle(UI.muted).font(.system(size: 13))
      }
      if !run.terminal && !(paused && run.state == .review) {
        HStack {
          if run.state == .stopped {
            Button(run.reason == .changed ? "Проверить заново" : "Повторить со сбоя") {
              do {
                try owner.retryRun(run.id)
                Task { await owner.processAutomations() }
              } catch { report(error) }
            }.buttonStyle(Pill()).disabled(owner.automation.rule(run.kind)?.mode != .active)
          }
          Button(run.state == .review ? "Пропустить оставшиеся" : "Отменить запуск") {
            do {
              if run.state == .review { try owner.finishReview(run.id) }
              else { try owner.cancelRun(run.id) }
            } catch { report(error) }
          }.buttonStyle(Pill()).accessibilityIdentifier("automation.cancel")
        }.disabled(saving)
      }
      Rule()
      Text(error != nil && run.delivered ? "Ход первоначальной проверки" : "Ход проверки").font(.system(size: 15, weight: .medium))
      VStack(alignment: .leading, spacing: 10) {
        ForEach(Array(AutomationRun.Step.allCases.enumerated()), id: \.offset) { i, step in
          HStack(spacing: 9) {
            Glyph(run.completed.contains(step) ? "checkmark.circle" : "circle", 15)
              .foregroundStyle(run.completed.contains(step) ? Color.primary : UI.muted)
            Text(run.kind.steps[i])
          }
        }
      }
        .foregroundStyle(UI.muted).font(.system(size: 14))
    }
    .task(id: Request(run: run, version: owner.automation.rule(run.kind)?.version, reload: reload)) {
      checking = false
      error = nil
      failedOffer = nil
      offers = []
      library.inboxSettings.read.insert(.automation(project: owner.uid, run: run.id))
      guard run.state == .review, !paused else { return }
      checking = true
      defer { if !Task.isCancelled { checking = false } }
      do {
        let rows = try await owner.reviewRun(run.id)
        try Task.checkCancellation()
        offers = rows
      } catch is CancellationError { return }
      catch { if !Task.isCancelled { report(error) } }
    }
  }

  private var visibleOffers: [AutomationOffer] {
    guard !checking, run.state == .review else { return [] }
    return offers.filter { $0.run == run.id && owner.canReview($0) }
  }

  @ViewBuilder private var review: some View {
    Rule()
    if checking { ProgressView().controlSize(.small) }
    else if paused {
      Text("Чтобы подтвердить предложения, выбери «К сценариям» → «Возобновить».").foregroundStyle(UI.muted)
    } else {
      let available = visibleOffers
      if available.isEmpty {
        if error == nil {
          Text("Предложения отложены, уже обработаны или потеряли актуальность.").foregroundStyle(UI.muted)
        }
        Button("Проверить снова") { reload += 1 }
          .buttonStyle(Pill()).accessibilityIdentifier("automation.reviewAgain")
      } else if available.count < run.pending.count {
        Text("Некоторые предложения отложены, уже обработаны или потеряли актуальность.")
          .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      }
      ForEach(available) { offer in
        let row = offer.row
        VStack(alignment: .leading, spacing: 10) {
          let number = run.report?.choices.firstIndex(of: row.approvalID)
          Text((number.map { "№\($0 + 1) · " } ?? "") + row.title).font(.system(size: 16, weight: .semibold))
          Text(row.reason).foregroundStyle(UI.muted)
          ForEach(row.evidence.indices, id: \.self) { i in
            let proof = row.evidence[i]
            Button {
              saving = true
              error = nil
              Task {
                defer { saving = false }
                do { try await library.openInsightSource(proof.source, for: row, offer: offer) }
                catch { report(error, row: row) }
              }
            } label: {
              InsightQuote(item: proof)
            }.buttonStyle(Press()).disabled(saving).accessibilityIdentifier("automation.source.\(i)")
          }
          Button(row.kind == .conflict ? "Отметить проверенным" : "Создать задачу") {
            saving = true
            error = nil
            Task {
              defer { saving = false }
              do { try await library.confirmInsight(offer, runID: run.id) }
              catch { report(error, row: row) }
            }
          }.buttonStyle(Pill(primary: true)).disabled(saving).accessibilityIdentifier("automation.approve")
          if failedOffer == row.id, let error { Text(error).foregroundStyle(UI.danger).fixedSize(horizontal: false, vertical: true) }
        }
        Rule()
      }
    }
  }

  private func report(_ problem: Error, row: ProjectInsight? = nil) {
    failedOffer = row?.id
    error = (problem as? InsightProblem ?? .unreadable).localizedDescription
  }
}
