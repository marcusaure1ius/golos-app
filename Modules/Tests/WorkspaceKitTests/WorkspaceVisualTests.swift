import AppKit
import SwiftUI
import Testing
@testable import WorkspaceKit

/// Render only our own view tree. No screen recording, desktop activation,
/// UI automation access, user workspace or connected data are required.
@MainActor
struct WorkspaceVisualTests {
  enum Scene: String, CaseIterable {
    case task, narrow, board, list, newTask, deadline, inbox, search, project, transcript
    case appearance, blank, quick, conversation, tooltip, attachments
    case agentConsent, agentReview, agentSaved, agentStopped
    case agentBrief, boardConnect, boardConflict, boardDecision, boardConfirm, boardTasks, suggestions, notificationOptions
    case rules, ruleHistory, ruleResult
    case boardLocal, rulePaused, ruleSource
    case boardHeld, boardPending, inboxCompact, ruleCompact, ruleCompleted, ruleMissing

    var size: CGSize {
      switch self {
      case .boardDecision, .boardConfirm: CGSize(width: 672, height: 510)
      case .boardHeld: CGSize(width: 680, height: 835)
      case .quick: CGSize(width: 366, height: 106)
      case .conversation: CGSize(width: 366, height: 650)
      case .board, .newTask, .narrow, .appearance, .agentConsent, .agentStopped,
           .boardConnect, .rules, .notificationOptions, .inboxCompact, .ruleCompact, .ruleMissing, .rulePaused, .ruleSource, .boardPending: CGSize(width: 960, height: 635)
      default: CGSize(width: 1360, height: 812)
      }
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["GOLOS_WORKSPACE_RENDER"] != nil))
  func workspaceScreens() async throws {
    let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GOLOS_WORKSPACE_RENDER"]))
    _ = NSApplication.shared
    // The command-line runner has no .app resources. Use the exact same
    // artwork and the same status-action affordance as the shipped host.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let brand = try #require(NSImage(contentsOf: root.appendingPathComponent("golos-meet/Brand.png")))
    let prior = WorkspaceStatus.actions
    WorkspaceStatus.actions = {}
    defer { WorkspaceStatus.actions = prior }
    for scene in Scene.allCases {
      for dark in [false, true] {
        let data = try await render(scene, brand: brand, dark: dark)
        let name = scene.rawValue + (dark ? "-dark.png" : "-light.png")
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
      }
    }
    if let directory = ProcessInfo.processInfo.environment["GOLOS_COMPOSER_RENDER"] {
      let compact = URL(fileURLWithPath: directory, isDirectory: true)
      try FileManager.default.createDirectory(at: compact, withIntermediateDirectories: true)
      for dark in [false, true] {
        let data = try await render(.attachments, brand: brand, dark: dark, crowded: true)
        try data.write(to: compact.appendingPathComponent(dark ? "dark.png" : "light.png"), options: .atomic)
        let alert = try await render(.attachments, brand: brand, dark: dark, crowded: true, alert: true)
        try alert.write(to: compact.appendingPathComponent(dark ? "notice-dark.png" : "notice-light.png"), options: .atomic)
      }
    }
  }

  private func render(_ scene: Scene, brand: NSImage, dark: Bool, crowded: Bool = false, alert: Bool = false) async throws -> Data {
    let size = crowded ? CGSize(width: 960, height: 635) : scene.size
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let board = TestBoard(environmentID: try #require(UUID(uuidString: "60411d10-ae55-40f7-8113-a66e98074a77")))
    var decision: ConstanceReplica.Review?
    var confirmation: ConstanceReviewView.Confirmation?
    defer { withExtendedLifetime(board) {} }
    let library = Library(location: temporary.appendingPathComponent("Workspace.json"), knowledge: board.knowledge)
    defer { library.pending?.cancel() }
    library.url = nil
    let agent = scene.rawValue.hasPrefix("agent") ? AgentFixture() : nil
    defer { withExtendedLifetime(agent) {} }
    if let agent {
      library.projects = [agent.m]
      agent.m.host = library
      agent.m.right = false
      agent.m.replyMode = .agent
      agent.stepJSON = AgentFixture.comparisonPlan
      agent.route = ModelRoute(endpoint: try ModelEndpoint("http://127.0.0.1:8080/v1"), model: "local-model")
    }
    if [.boardLocal, .rulePaused, .ruleSource, .boardHeld, .boardPending, .inboxCompact, .ruleCompact, .ruleCompleted, .ruleMissing,
        .rules, .ruleHistory, .ruleResult, .suggestions, .notificationOptions, .boardConnect, .boardConflict, .boardDecision, .boardConfirm, .boardTasks].contains(scene) {
      let project = Model.empty(name: "Запуск сервиса")
      project.work = [.init(id: 1, name: "Обновить прототип", stage: .doing),
                      .init(id: 2, name: "Утвердить состав группы", stage: .done)]
      library.projects = [project]
      library.wire(project)
    }
    let model = library.m
    model.save = nil
    model.work[0].due = "15 марта 2027"
    model.work[1].due = "18 марта 2027"
    // Use a local civil date. March 10 is today and March 15 is selected.
    // Both marks must be deterministic even when the system date rolls over.
    library.updateDay(try #require(TaskDeadline.calendar.date(from: DateComponents(year: 2027, month: 3, day: 10))))
    model.appearance = dark ? "Тёмная" : "Светлая"
    let panel = scene == .quick || scene == .conversation
    switch scene {
    case .task, .narrow, .tooltip, .attachments, .search: model.open(.task)
    case .board, .list:
      model.open(.tasks)
      model.board = scene == .board
      model.expanded = scene == .board
    case .newTask: model.newTask()
    case .deadline: model.dateEditor = .existing(model.work[0].id)
    case .project, .transcript: break
    case .inbox: model.inbox = true
    case .appearance: model.settings = true; model.preference = .appearance
    case .blank: model.newChat(); model.right = false
    case .agentBrief:
      let fixture = try #require(agent)
      model.startProjectBrief()
      let turn = try #require(model.threads[model.current].messages.last)
      await model.answerTasks[turn.id]?.value
      #expect(model.replyMode == .local)
      #expect(fixture.message.citations.contains { $0.taskID != nil })
    case .notificationOptions: model.browse(.preferences(.notifications))
    case .boardHeld, .boardPending, .boardLocal:
      model.work = []
      try model.connectBoard(board.config(model), board: board.snapshot, key: "test-only")
      model.work.append(.init(id: 2, name: "Договор с подрядчиком", who: "Юля", note: "Проверить срок", prefix: "T"))
      let original = try #require(try model.constance?.review(2, work: model.work))
      try model.approveBoardChange(original)
      let cardID = try #require(UUID(uuidString: "091983ac-70ed-416a-808d-ecbf5db22e09"))
      board.rows.append(.init(id: cardID, columnId: board.columns[0].id, title: "Договор для согласования",
                              description: "Приложить новую версию", updatedAt: "2"))
      try await model.syncBoard(using: board, sendApproved: false)
      let held = try #require(try model.constance?.review(2, work: model.work))
      #expect(held.record?.intent?.heldBeforePost == true)
      if scene == .boardHeld { decision = held }
      else if scene == .boardLocal {
        try model.resolveBoardChange(held, keepingLocal: true)
        model.constance?.refreshed = Date(timeIntervalSince1970: 1_797_800_000)
        #expect(model.constance?.ignored == [2])
        #expect(try model.constance?.reviews(for: model.work).isEmpty == true)
        model.openConstance()
      } else {
        model.work.append(.init(id: 3, name: "Проверить приложение", prefix: "T"))
        try model.approveBoardChange(try #require(try model.constance?.review(3, work: model.work)))
        #expect(model.constance?.activity.count == 2)
        model.open(.tasks)
        model.side = false
      }
    case .boardConnect, .boardConflict, .boardDecision, .boardConfirm, .boardTasks:
      if scene != .boardConnect {
        model.work = []
        try model.connectBoard(board.config(model), board: board.snapshot, key: "test-only")
        model.work[0].name = "Согласовать смету на запуск"
        board.rows[0].title = "Пересчитать смету на июль"
        try await model.syncBoard(using: board)
        model.constance?.refreshed = Date(timeIntervalSince1970: 1_797_800_000)
        let changes = try #require(try model.constance?.reviews(for: model.work))
        try #require(changes.count == 1 && changes[0].reason == .conflict)
        if scene == .boardDecision || scene == .boardConfirm { decision = changes[0] }
        if scene == .boardConfirm {
          confirmation = try await ConstanceReviewView.Confirmation(changes[0], in: model)
          try #require(board.actions.isEmpty && model.constance?.records[changes[0].id]?.intent == nil)
        }
      }
      if scene == .boardTasks { model.open(.tasks) }
      else { model.openConstance() }
    case .inboxCompact:
      let now = Date(timeIntervalSince1970: 1_797_800_000)
      let title = "Условия запуска сервиса в нескольких подразделениях и лимиты на приём заявок"
      model.meetings = [.init(name: title, text: "01:18 Юля — Решили: лимит заявок равен 21.", date: now)]
      model.docs = [.init(url: URL(fileURLWithPath: "/virtual/Условия запуска сервиса.txt"),
                          text: "Условия\nЛимит заявок равен 12.", status: "Готово")]
      await model.refreshInsights(at: now, force: true)
      #expect(model.insights?.rows.first?.evidence.count == 2)
      model.side = false
      model.open(.task)
      model.inbox = true
    case .rules, .ruleHistory, .ruleResult, .suggestions, .rulePaused, .ruleSource, .ruleCompact, .ruleCompleted, .ruleMissing:
      let now = Date(timeIntervalSince1970: 1_797_800_000)
      model.meetings = [.init(name: "Подготовка к запуску",
        text: "01:15 Лев — Подготовлю смету.\n01:32 Мария — Согласую протокол.", date: now)]
      if scene == .ruleCompact {
        model.meetings[0].name += " сервиса в нескольких подразделениях и проверка готовности к приёмке"
        model.meetings[0].text = """
          01:15 Лев — Подготовлю смету.
          01:32 Мария — Согласую протокол по приёмке и согласованию условий запуска для всех подразделений.
          """
      }
      if scene == .suggestions {
        await model.refreshInsights(at: now, force: true)
        #expect(model.insights?.rows.count == 2)
        model.inbox = true
      } else {
        model.browse(.preferences(.automations))
        if scene != .rules {
          let preview = try await model.previewAutomation(.meeting, now: now)
          try await model.enableAutomation(preview, at: now)
          try await model.runAutomationNow(.meeting, now: now)
          let run = try #require(model.automation.runs.first)
          #expect(run.report?.missing == 2, "Оба поручения должны быть доступны в сцене \(scene.rawValue)")
          model.selectedRun = scene == .ruleHistory ? nil : run.id
          if [.ruleCompact, .ruleCompleted, .ruleMissing, .rulePaused, .ruleSource].contains(scene) {
            model.runOrigin = model.uid
          }
          if scene == .ruleMissing { model.meetings = [] }
          if scene == .rulePaused { try model.setAutomation(.meeting, mode: .paused) }
          if scene == .ruleSource {
            let offers = try await model.reviewRun(run.id)
            let link = try #require(offers.first?.row.links.first)
            let offer = try #require(offers.first)
            try await library.openInsightSource(link, for: offer.row, offer: offer)
            #expect(model.viewedMeeting == model.meetings.first?.id)
            #expect(model.runReturn?.run == run.id)
          }
          if scene == .ruleCompleted {
            let offers = try await model.reviewRun(run.id)
            let first = try #require(offers.first)
            try await library.confirmInsight(first, runID: run.id)
            try model.finishReview(run.id)
            let receipts = model.automation.runs[0].receipts
            model.automation.runs[0].receipts = receipts.map {
              .init(choice: $0.choice, created: $0.created, approved: $0.approved, date: now.addingTimeInterval(90))
            }
            #expect(model.automation.runs[0].state == .done)
          }
        }
      }
    case .agentConsent, .agentReview, .agentSaved, .agentStopped:
      let fixture = try #require(agent)
      let approve = scene == .agentReview || scene == .agentSaved
      try await fixture.send(AgentFixture.compare, approve: approve)
      if approve {
        let review = try #require(fixture.review)
        #expect(review.canApply)
        if scene == .agentSaved {
          await review.apply(to: model)
          #expect(fixture.message.agentSavedTasks == [3])
        }
      } else {
        #expect(fixture.message.status == .prepared)
        if scene == .agentStopped { model.stopReply(fixture.message.id) }
      }
    case .quick, .conversation:
      library.quick = QuickController(library: library)
      library.quick?.progress = scene == .quick ? 0 : 1
    }
    if crowded {
      model.attach(Attachment(.meeting))
      model.attach(Attachment(.doc))
      model.attach(Attachment(model.work[0]))
      if alert {
        model.threads[model.current].alertText = "ML-24 · Обновить схему расчёта признаков. Проверь срок и договорённость о проверке выборки."
      }
      model.threads[model.current].draft = """
        Сопоставь схему с расшифровкой.
        Найди разницу в порядке расчёта.
        Что нужно уточнить?
        Кто отвечает за проверку?
        Какие сроки называли?
        Приведи цитаты.
        """
    }
    let layers = Layers()
    let content = Group {
      if panel { QuickPanel().background(dark ? Color.black : Color.white) }
      else if let decision {
        ConstanceReviewView(item: decision, confirmation: confirmation, close: {}).buttonStyle(.plain).font(.system(size: 13.5))
          .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          .background(Color(nsColor: .windowBackgroundColor))
      } else { Root() }
    }.environment(model).environment(library).environment(layers)
      .environment(\.workspaceBrand, brand)
      .environment(\.colorScheme, dark ? .dark : .light)
      .environment(\.locale, Locale(identifier: "ru_RU"))
      .transaction { $0.disablesAnimations = true }
      .frame(width: size.width, height: size.height)
    let rect = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let view = NSHostingView(rootView: content)
    window.contentView = view
    defer { window.contentView = nil; window.close() }
    view.layoutSubtreeIfNeeded()
    // The conversation restores its scroll position after the first layout.
    // Capture the actionable bottom of a long plan and the save receipt.
    try await Task.sleep(for: .milliseconds(agent == nil ? 125 : 460))
    view.layoutSubtreeIfNeeded()
    if scene == .search || scene == .project || scene == .transcript {
      // Open overlays after laying out the workspace, as with a user action.
      // Otherwise the AppKit editors can compete for their initial sizing.
      if scene == .search { model.search = true }
      else if scene == .project { library.creating = true }
      else { model.meetingForm = true }
      view.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(280))
      view.layoutSubtreeIfNeeded()
    }
    // These are in-process gallery states, not a hardware pointer test.
    if scene == .attachments || scene == .tooltip {
      let menu = scene == .attachments
      NotificationCenter.default.post(name: .init(menu ? "TestPopup" : "TestHover"),
        object: menu ? "Прикрепить к сообщению" : "Поиск   ⌘K", userInfo: ["layers": layers])
      try await Task.sleep(for: .milliseconds(menu ? 160 : 550))
      view.layoutSubtreeIfNeeded()
      if menu {
        #expect(layers.menu != nil)
        #expect(!layers.anchor.isEmpty)
      } else {
        #expect(layers.hint == "Поиск   ⌘K")
        #expect(!layers.tipRect.isEmpty)
      }
    }
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
    view.cacheDisplay(in: rect, to: bitmap)
    return try #require(bitmap.representation(using: .png, properties: [:]))
  }
}
