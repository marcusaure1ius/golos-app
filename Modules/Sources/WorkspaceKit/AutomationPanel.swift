import SwiftUI

struct AutomationPanel: View {
  @Environment(Model.self) private var m
  @Environment(Library.self) private var library
  @State private var target: UUID?

  var body: some View {
    let projects = library.projects.filter { !$0.demo }
    let selected = projects.first { $0.uid == (target ?? m.uid) } ?? projects.first
    VStack(alignment: .leading, spacing: 20) {
      if let owner = selected {
        HStack(spacing: 10) {
          GlyphLabel("Проект", systemImage: "folder").foregroundStyle(UI.muted)
          WorkspaceChoice("Проект для автоматизаций", selection: Binding(
            get: { owner.uid }, set: { owner.runOrigin = nil; target = $0 }), choices: projects.map(\.uid), width: 286) { id in
            projects.first { $0.uid == id }.map { library.projectLabel($0) } ?? "Проект недоступен"
          }.accessibilityIdentifier("automation.project")
        }
        if let id = owner.selectedRun, let run = owner.automation.run(id) {
          AutomationResult(owner: owner, run: run).id(run.id)
        } else {
          AutomationRules(owner: owner).id(owner.uid)
        }
      } else {
        Text("Создай свой проект, чтобы настроить обзор и разбор встреч.").foregroundStyle(UI.muted)
        Button("Создать проект") {
          m.settings = false
          library.editing = nil
          library.creating = true
        }.buttonStyle(Pill(primary: true))
      }
    }.frame(maxWidth: .infinity, alignment: .leading).font(.system(size: 15))
  }
}

private struct AutomationRules: View {
  let owner: Model
  @State private var limit = 10
  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Text("Сценарии работают на этом Mac, пока открыт Голос. Результаты появятся во «Входящих». Создание задач и отправку в Constance ты подтверждаешь отдельно.")
        .foregroundStyle(UI.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
      ForEach(AutomationKind.allCases, id: \.self) { kind in
        Rule()
        AutomationRuleView(owner: owner, kind: kind)
      }
      if let error = owner.automationError {
        Text(error.localizedDescription).foregroundStyle(UI.danger)
      }
      if !owner.automation.runs.isEmpty {
        Rule()
        Text("Журнал запусков").font(.system(size: 17, weight: .semibold))
        VStack(spacing: 2) {
          ForEach(owner.automation.runs.prefix(limit)) { run in
            Button {
              owner.selectedRun = run.id
            } label: {
              HStack(spacing: 12) {
                Glyph(run.kind.icon, 18)
                VStack(alignment: .leading, spacing: 4) {
                  Text(run.kind.title).fontWeight(.medium)
                  Text(run.time).font(.system(size: 13)).foregroundStyle(UI.muted)
                }
                Spacer()
                Text(run.state.label).font(.system(size: 13)).foregroundStyle(UI.muted)
                Glyph("chevron.right", 14).foregroundStyle(UI.muted)
              }.multilineTextAlignment(.leading).padding(10).hover()
            }.buttonStyle(Press()).accessibilityIdentifier("automation.result")
          }
        }.padding(.horizontal, -10)
        if limit < owner.automation.runs.count {
          Button("Показать ещё") { limit += 10 }.buttonStyle(Pill())
        }
      }
    }
  }
}

private struct AutomationRuleView: View {
  let owner: Model
  let kind: AutomationKind
  @State private var hour = 9
  @State private var preview: AutomationPreview?
  @State private var busy = false
  @State private var disabling = false
  @State private var error: String?

  private var key: String { "automation." + kind.rawValue }
  private var rule: AutomationRule? { owner.automation.rule(kind) }
  private func time(_ value: Int) -> String { String(format: "%02d:00", value) }

  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      HStack(spacing: 10) {
        Glyph(kind.icon, 18)
        Text(kind.title).font(.system(size: 17, weight: .semibold))
        Spacer(minLength: 3)
        Text(rule?.mode.label ?? "Выключено").foregroundStyle(UI.muted).font(.system(size: 13))
      }
      if kind == .meeting {
        Text("Когда появится расшифровка, найду поручения без задач и сверю решения с документами.").foregroundStyle(UI.muted)
      } else if let rule {
        Text("Каждый день в \(time(rule.hour)) по местному времени. Если Mac спит, проверю после пробуждения в тот же день.")
          .foregroundStyle(UI.muted)
      } else {
        HStack(spacing: 6) {
          Text("Каждый день в").foregroundStyle(UI.muted)
          WorkspaceChoice("Час обзора", selection: $hour, choices: Array(0..<24), width: 124, label: time)
            .onChange(of: hour) { _, _ in preview = nil }
            .accessibilityIdentifier("automation.hour")
          Text("по местному времени").foregroundStyle(UI.muted)
        }
      }
      if let rule {
        if disabling {
          Text("Текущие запуски остановятся. Журнал и уже созданные задачи останутся.")
          HStack {
            Button("Отмена") { disabling = false }.buttonStyle(Pill())
            Button("Выключить сценарий") {
              action { try owner.setAutomation(kind, mode: nil); disabling = false }
            }.buttonStyle(Pill(danger: true)).accessibilityIdentifier(key + ".disable")
          }
        } else {
          if rule.mode == .paused {
            Text(kind == .meeting ? "После возобновления проверю встречи, добавленные за время паузы." :
              "После возобновления подготовлю сегодняшний обзор, если его время уже наступило.")
              .foregroundStyle(UI.muted).font(.system(size: 13))
          }
          ViewThatFits(in: .horizontal) {
            HStack { controls(rule) }
            VStack(alignment: .leading) { controls(rule) }
          }
        }
      } else if let preview {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(kind.steps.indices, id: \.self) { i in
            HStack(alignment: .firstTextBaseline, spacing: 10) {
              Text("\(i + 1)").monospacedDigit().foregroundStyle(UI.muted)
              Text(kind.steps[i])
            }
          }
          Rule()
          Text("Пример на текущих данных").fontWeight(.medium)
          if kind == .meeting, preview.event == nil {
            Text("В проекте ещё нет встреч. После первой расшифровки покажу поручения без задач и расхождения.")
          } else {
            if kind == .meeting, let event = preview.event, let name = preview.scan.inputs.title(for: event) {
              Text(name).foregroundStyle(UI.muted).lineLimit(2)
            }
            Text(preview.report.summary(for: kind)).lineSpacing(4)
          }
          Text("До 12 встреч за проверку и по 20 документов из проекта и локальных папок. Предпросмотр ничего не сохраняет.")
            .font(.system(size: 13)).foregroundStyle(UI.muted)
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(16)
          .background(UI.faint, in: RoundedRectangle(cornerRadius: 13))
        HStack {
          Button("Включить") { action { try await owner.enableAutomation(preview); self.preview = nil } }
            .buttonStyle(Pill(primary: true)).accessibilityIdentifier(key + ".enable")
          Button("Отмена") { self.preview = nil; error = nil }.buttonStyle(Pill())
        }
      } else {
        Text("Перед включением посмотри пример на данных проекта.").font(.system(size: 13)).foregroundStyle(UI.muted)
        Button("Предпросмотр") {
          let hour = hour
          action { preview = try await owner.previewAutomation(kind, hour: hour) }
        }.buttonStyle(Pill()).accessibilityIdentifier(key + ".preview")
      }
      if busy { ProgressView().controlSize(.small) }
      if let error { Text(error).foregroundStyle(UI.danger).font(.system(size: 14)) }
    }.fixedSize(horizontal: false, vertical: true).disabled(busy)
  }

  @ViewBuilder private func controls(_ rule: AutomationRule) -> some View {
    let active = rule.mode == .active
    if active {
      Button("Запустить сейчас") { action { try await owner.runAutomationNow(kind) } }
        .buttonStyle(Pill()).disabled(owner.runningAutomation || (kind == .meeting && owner.meetings.isEmpty && owner.recordings.isEmpty))
        .accessibilityIdentifier(key + ".run")
    }
    Button(active ? "Пауза" : "Возобновить") {
      action { try owner.setAutomation(kind, mode: active ? .paused : .active) }
    }.buttonStyle(Pill()).accessibilityIdentifier(key + ".pause")
    Button("Выключить") { disabling = true }.buttonStyle(Pill()).accessibilityIdentifier(key + ".stop")
  }

  private func action(_ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    error = nil
    Task {
      defer { busy = false }
      do { try await operation() }
      catch {
        preview = nil
        self.error = (error as? InsightProblem ?? .unreadable).localizedDescription
      }
    }
  }
}

extension InsightScan.Inputs {
  func title(for token: String) -> String? {
    manual.first { Attachment($0).meetingToken == token }?.name ??
      remote.first { Attachment($0).meetingToken == token }?.name
  }
}

extension AutomationRun {
  var time: String {
    started.formatted(.dateTime.locale(Locale(identifier: "ru_RU")).day().month(.wide).year().hour().minute())
  }
}
