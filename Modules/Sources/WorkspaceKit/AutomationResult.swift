import SwiftUI

struct AutomationResult: View {
  @Environment(Library.self) private var library
  let owner: Model
  let run: AutomationRun
  @State private var offers = [ProjectInsight]()
  @State private var error: String?
  @State private var saving = false
  @State private var checking = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Button { owner.selectedRun = nil } label: {
        GlyphLabel("К сценариям", systemImage: "arrow.left").padding(6).hover().padding(.leading, -6)
      }.buttonStyle(Press())
      Rule()
      Text(run.kind.title).font(.system(size: 19, weight: .semibold))
      Text(run.time + " · " + run.state.label).foregroundStyle(UI.muted)
      if let key = run.meeting, let name = InsightScan.Inputs(owner).title(for: key) {
        Text(name).fontWeight(.medium).lineLimit(2)
      }
      VStack(alignment: .leading, spacing: 10) {
        ForEach(Array(AutomationRun.Step.allCases.enumerated()), id: \.offset) { i, step in
          HStack(spacing: 9) {
            Glyph(run.completed.contains(step) ? "checkmark.circle" : "circle", 15)
              .foregroundStyle(run.completed.contains(step) ? Color.primary : UI.muted)
            Text(run.kind.steps[i])
          }
        }
      }
      if let report = run.report, run.delivered {
        Text(report.summary).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading).padding(14).background(UI.faint, in: RoundedRectangle(cornerRadius: 13))
      }
      if let reason = run.reason { Text(reason.label).foregroundStyle(UI.muted) }
      if !run.receipts.isEmpty {
        Text("Решения").font(.system(size: 16, weight: .semibold))
        ForEach(run.receipts, id: \.choice) { receipt in
          HStack(spacing: 12) {
            Text(receipt.date.formatted(.dateTime.locale(Locale(identifier: "ru_RU")).day().month().hour().minute()))
              .foregroundStyle(UI.muted)
            if let id = receipt.created {
              if let task = owner.work.first(where: { $0.id == id }) {
                Button("Создана задача \(task.code)") {
                  library.visit(owner) { owner.settings = false; owner.view(Attachment(task)) }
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
      if let error { Text(error).foregroundStyle(UI.danger) }
      if run.state == .review { review }
      if !run.terminal {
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
    }
    .task(id: run) {
      offers = []
      library.inboxSettings.read.insert(.automation(project: owner.uid, run: run.id))
      guard run.state == .review else { return }
      checking = true
      defer { checking = false }
      do {
        let rows = try await owner.reviewRun(run.id)
        try Task.checkCancellation()
        offers = rows
      } catch is CancellationError { return }
      catch { report(error) }
    }
  }

  @ViewBuilder private var review: some View {
    Rule()
    if checking { ProgressView().controlSize(.small) }
    else if owner.automation.rule(run.kind)?.mode == .paused {
      Text("Сценарий на паузе. Возобнови его, чтобы подтвердить предложения.").foregroundStyle(UI.muted)
    } else {
      let valid = owner.insights?.matches(owner) == true
      let available = valid ? offers : []
      if available.count < run.pending.count {
        Text("Часть предложений устарела. Запусти новую проверку по текущим материалам.")
          .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
      }
      ForEach(available) { row in
        VStack(alignment: .leading, spacing: 10) {
          Text(row.title).font(.system(size: 16, weight: .semibold))
          Text(row.reason).foregroundStyle(UI.muted)
          ForEach(row.evidence.indices, id: \.self) { i in
            let proof = row.evidence[i]
            Button {
              guard owner.canCite(row.links) else { report(InsightProblem.stale); return }
              library.visit(owner) { owner.settings = false; owner.view(proof.source) }
            } label: {
              VStack(alignment: .leading, spacing: 5) {
                Text(proof.source.name).foregroundStyle(UI.blue)
                Text(proof.fragment).lineSpacing(3)
              }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                .padding(11).background(UI.faint, in: RoundedRectangle(cornerRadius: 11)).hover(false, 11)
            }.buttonStyle(Press())
          }
          Button(row.kind == .conflict ? "Отметить проверенным" : "Создать задачу") {
            saving = true
            error = nil
            Task {
              defer { saving = false }
              do { try await library.confirmInsight(row, runID: run.id) }
              catch { report(error) }
            }
          }.buttonStyle(Pill(primary: true)).disabled(saving).accessibilityIdentifier("automation.approve")
        }
        Rule()
      }
    }
  }

  private func report(_ problem: Error) {
    error = (problem as? InsightProblem ?? .unreadable).localizedDescription
  }
}
