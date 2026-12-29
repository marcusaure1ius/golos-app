import AppKit
import SwiftUI

import DictationKit

/// Re-evaluating the host's observable library must not decode the entire chat
/// file on every update. StateObject's autoclosure constructs it once per window.
@MainActor private final class WorkspaceSession: ObservableObject {
  let library: Library
  let location: URL?
  init(location: URL?, catalog: WorkspaceCatalog?, knowledge: WorkspaceKnowledge?) {
    self.location = location
    library = WorkspaceLifetime.shared.open(at: location) {
      Library(location: location, catalog: catalog, knowledge: knowledge)
    }
  }
}

@MainActor public struct WorkspaceView: View {
  @Environment(\.openWindow) private var openWindow
  @StateObject private var session: WorkspaceSession
  private var library: Library { session.library }
  private let catalogLoaded: Bool
  private let catalogError: String?
  private let documentIndex: [UUID: [WorkspaceDocument]]
  private let records: RecordContent
  private let recordings: WorkspaceRecordings
  public init(location: URL? = nil, projects: [WorkspaceProject] = [],
              knowledge: WorkspaceKnowledge? = nil, documents: [UUID: [WorkspaceDocument]] = [:],
              catalog: WorkspaceCatalog? = nil, catalogLoaded: Bool = true, catalogError: String? = nil,
              recordings: WorkspaceRecordings = .init(), records: (@MainActor (WorkspaceDestination) -> AnyView)? = nil) {
    self.recordings = recordings
    self.records = RecordContent(projects: projects, render: records)
    self.catalogLoaded = catalogLoaded
    self.catalogError = catalogError
    documentIndex = documents
    _session = StateObject(wrappedValue: WorkspaceSession(location: location, catalog: catalog, knowledge: knowledge))
  }
  @State private var layers = Layers()
  var m: Model { library.m }
  public var body: some View {
      Root().environment(\.recordContent, records).environment(m).environment(library).environment(layers).id(m.uid).preferredColorScheme(
        m.preferred
      )
      .onChange(of: catalogLoaded ? records.projects : nil, initial: true) { _, projects in
        if let projects { library.synchronize(projects) }
      }
      .onChange(of: documentIndex, initial: true) { _, index in library.syncDocuments(index) }
      .onChange(of: catalogError, initial: true) { _, error in
        if let error { library.catalogueUnavailable(); library.m.warning = error }
      }
      .frame(minWidth: 940, minHeight: 620).ignoresSafeArea()
      .background(WindowProbe(library: library, layers: layers))
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
        _ in layers.dismiss()
      }
      .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in library.updateDay() }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        library.updateDay()
        library.updateRecordings(recordings.updates())
      }
      .onChange(of: m.inbox) { _, visible in
        if visible { library.updateRecordings(recordings.updates()) }
      }
      .task(id: m.inbox) {
        if m.inbox { await library.refreshInsights() }
      }
      .task(id: library.projects.map(\.uid)) {
        for project in library.projects { project.recordingSource = recordings }
        while !Task.isCancelled {
          library.updateDay()
          library.updateRecordings(recordings.updates())
          do { try await Task.sleep(for: .seconds(10)) } catch { return }
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .init("Golos.workspace"))) { note in
        guard let action = note.object as? WorkspaceAction else { return }
        guard !library.busy, !library.creating, !m.modal else { NSSound.beep(); return }
        if action != .quick { library.window?.makeKeyAndOrderFront(nil) }
        switch action {
        case .quick: library.quick?.toggle()
        case .create: m.search = false; library.creating = true
        case .inbox: m.material = nil; m.settings = false; m.search = false; m.expanded = false; m.inbox = true
        case .search: m.settings = false; m.search.toggle()
        case .chat: m.newChat()
        case .task: m.newTask()
        case .sidebar: m.sidebar()
        case .inspector: m.toggleRight()
        case .back: m.back()
        case .forward: m.forward()
        case .settings:
          m.search = false
          if let page = WorkspaceAction.requestedPage {
            WorkspaceAction.requestedPage = nil
            m.preference = page
            m.settings = true
          } else if m.settings { m.closePreferences() }
          else { m.settings = true }
        }
      }
      .onDisappear {
        library.quick?.close()
        WorkspaceLifetime.shared.close(library)
      }
      .onAppear {
        WorkspaceLifetime.shared.appear(library, at: session.location)
        let open = openWindow
        WorkspaceAction.reopen = { open(id:"workspace") }
        #if GALLERY || UITEST
          NSApp.setActivationPolicy(.accessory)
        #else
          NSApp.setActivationPolicy(.regular)
          NSApp.activate(ignoringOtherApps: true)
        #endif
      }
  }
}
@MainActor public struct WorkspaceCommands: Commands {
    public init() {}
    public var body: some Commands {
      CommandMenu("Проект") {
        ForEach(WorkspaceAction.allCases, id: \.self) { a in
          Button(a.rawValue) { a.send() }.keyboardShortcut(a.key, modifiers: a.modifiers)
        }
      }
    }
}
public enum WorkspaceAction: String, CaseIterable {
    case quick = "Быстрый вопрос", create = "Создать проект", inbox = "Входящие", search = "Поиск",
      chat = "Новый чат", task = "Новая задача", sidebar = "Боковое меню", inspector = "Правая панель",
      back = "Назад", forward = "Вперёд", settings = "Настройки"
    @MainActor static var requestedPage: PreferencePage?
    @MainActor public static func preferences(_ page: PreferencePage) {
        requestedPage = page
        Self.settings.send()
    }
    var key: KeyEquivalent { ["g","p","i","k","n","n","s","i","[","]",","][Self.allCases.firstIndex(of:self)!] }
    var modifiers: EventModifiers {
      switch self {
      case .quick,.create,.inbox,.task: [.command,.shift]
      case .sidebar: [.command,.control]
      case .inspector: [.command,.option]
      default: [.command]
      }
    }
    @MainActor static weak var window: NSWindow?
    @MainActor static var reopen: (() -> Void)?
    @MainActor static var pending: Self?
    @MainActor public static func show() {
        NSApp.activate(ignoringOtherApps:true)
        if let window, window.isVisible { window.makeKeyAndOrderFront(nil) }
        else { reopen?() }
    }
    @MainActor static func deliverPending() {
        guard pending != nil else { return }
        Task { @MainActor in
            for _ in 0..<25 {
                try? await Task.sleep(for:.milliseconds(40))
                guard let next = pending else { return }
                guard window?.isKeyWindow == true else { continue }
                pending = nil
                next.send()
                return
            }
            pending = nil
        }
    }
    @MainActor public func send() {
        guard Self.window?.isVisible == true else {
            if self == .quick, let panel = WorkspaceLifetime.shared.quickWhenHidden {
                panel.toggle()
                return
            }
            Self.pending = self
            Self.show()
            Self.deliverPending()
            return
        }
        NotificationCenter.default.post(name:.init("Golos.workspace"),object:self)
    }
}
/// AppKit resets the standard buttons during title-bar layout. Keep their
/// actual hit areas on the same axis as the toolbar, including after resize.
@MainActor final class WindowControlAlignment: NSView {
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    center.removeObserver(self)
    guard let window else { return }
    for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification,
                 NSWindow.didExitFullScreenNotification, NSWindow.didDeminiaturizeNotification] {
      center.addObserver(self, selector: #selector(alignControls), name: name, object: window)
    }
    alignControls()
  }

  @objc func alignControls() {
    guard let window, !window.styleMask.contains(.fullScreen) else { return }
    let axis = window.frame.height - UI.bar / 2
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      guard let button = window.standardWindowButton(kind), let host = button.superview else { continue }
      let delta = axis - button.convert(button.bounds, to: nil).midY
      guard abs(delta) >= 0.5 else { continue }
      var origin = button.frame.origin
      origin.y += host.isFlipped ? -delta : delta
      button.setFrameOrigin(origin)
    }
  }
}

struct WindowProbe: NSViewRepresentable {
  let library: Library
  let layers: Layers
  func makeNSView(context: Context) -> NSView {
    let view = WindowControlAlignment()
    DispatchQueue.main.async {
      guard let w = view.window else { return }
      let m = library.m
      library.window = w
      WorkspaceAction.window = w
      layers.installDismissal(for: w, library: library)
      if library.quick == nil {
        let quick = QuickController(library: library)
        library.quick = quick

      }
      WorkspaceAction.deliverPending()
      w.titlebarAppearsTransparent = true
      w.titleVisibility = .hidden
      w.isMovableByWindowBackground = false
      view.alignControls()
      #if GALLERY || UITEST
        TestSession.start(w)
      #endif
      #if GALLERY
        Gallery.go(m, w, library, layers)
      #else
        if let screen = w.screen ?? NSScreen.main {
          #if DEBUG
            // Exercise the real, compact split layout on large CI displays.
            let environment = ProcessInfo.processInfo.environment
            if environment["GOLOS_UI_RUNNER"] == "1", environment["GOLOS_UI_COMPACT"] == "1",
               environment["GOLOS_MEET_UI_E2E"] == "1", environment["GOLOS_MEET_TEST_MODE"] == "1" {
              let area = screen.visibleFrame
              let size = NSSize(width: min(area.width, 1120), height: min(area.height, 735))
              w.setFrame(NSRect(origin: area.origin, size: size), display: true)
              return
            }
          #endif
          let visible = screen.visibleFrame.size
          w.setContentSize(
            NSSize(width: min(1460, visible.width - 32), height: min(890, visible.height - 38)))
          w.center()
        }
      #endif
    }
    return view
  }
  func updateNSView(_ v: NSView, context: Context) {}
}
enum UI {
  static let muted = GolosPalette.adaptive(\.muted)
  static let danger = GolosPalette.adaptive(\.danger)
  static let bar: CGFloat = 46
  static let line = Color.primary.opacity(0.10)
  static let faint = Color.primary.opacity(0.045)
  static let selected = Color.primary.opacity(0.063)
  static let blue = GolosPalette.adaptive(\.link)
  static let paper = Color(nsColor: .textBackgroundColor)
  static let rail = Color(
    nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        ? NSColor(white: 0.105, alpha: 1) : NSColor(white: 0.972, alpha: 1)
    })
}
struct Rule: View { var body: some View { Rectangle().fill(UI.line).frame(height: 0.6) } }
struct Border: View { var body: some View { Rectangle().fill(UI.line).frame(width: 0.6) } }
struct Hover: ViewModifier {
  @Environment(\.isEnabled) private var enabled
  var active: Bool = false
  var radius: CGFloat = 8
  @State private var over = false
  func body(content: Content) -> some View {
    content.contentShape(Rectangle()).background(
      RoundedRectangle(cornerRadius: radius).fill(active ? UI.selected : over && enabled ? UI.faint : .clear)
    ).liveHover { over = $0 }.animation(.easeOut(duration: 0.12), value: over)
  }
}
#if UITEST
  // Explicit probe of rendering at a sampled point. This does not generate macOS tracking events.
  private struct ProbeHover: ViewModifier {
    let change: (Bool) -> Void
    @State private var frame = CGRect.zero
    @State private var inside = false
    func body(content: Content) -> some View {
      content.onHover(perform: change)
        .onGeometryChange(for: CGRect.self) {
          $0.frame(in: .named("workspace"))
        } action: {
          frame = $0
        }
        .onReceive(NotificationCenter.default.publisher(for: .init("ProbePointer"))) { event in
          guard let p = event.object as? CGPoint else { return }
          let next = frame.contains(p)
          if inside != next {
            inside = next
            change(next)
          }
        }
    }
  }
#endif
extension View {
  // Deterministic gallery states are independent of the user's physical pointer.
  @ViewBuilder func liveHover(_ change: @escaping (Bool) -> Void) -> some View {
    #if GALLERY
      self
    #elseif UITEST
      self.modifier(ProbeHover(change: change))
    #else
      self.onHover(perform: change)
    #endif
  }
  func hover(_ active: Bool = false, _ radius: CGFloat = 8) -> some View {
    modifier(Hover(active: active, radius: radius))
  }
  func bar() -> some View {
    self.padding(.horizontal, 10).frame(height: UI.bar).background(
      Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
    ).overlay(alignment: .bottom) { Rule() }
  }
  func menuButton() -> some View {
    self.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
  }
}
struct Icon: View {
  let symbol: String, label: String, action: () -> Void
  var size: CGFloat
  init(_ symbol: String, _ label: String, _ size: CGFloat = 14, _ action: @escaping () -> Void) {
    self.symbol = symbol
    self.label = label
    self.size = size
    self.action = action
  }
  var body: some View {
    Button(action: action) {
      Glyph(symbol, size + 1).frame(
        width: 28, height: 28
      ).contentShape(Rectangle())
    }.hover().tip(label).accessibilityLabel(label)
  }
}
/// A warning stays visible for the entire window lifetime. Dismissing a
/// message must not make a read-only workspace look writable again.
private struct WorkspaceSaveNotice: View {
  @Environment(Library.self) private var library
  @State private var error: String?

  var body: some View {
    HStack(spacing: 14) {
      Glyph("folder", 18)
      VStack(alignment: .leading, spacing: 3) {
        Text(library.externalChange ? "Файл чатов и задач изменился в другом окне" : "Не удалось открыть историю чатов и задач")
          .font(.system(size: 14, weight: .semibold))
        Text(error ?? library.exportName.map { "Копия сохранена в «\($0)». В этом окне по-прежнему отключено сохранение." }
             ?? (library.externalChange
                 ? "Автосохранение остановлено. Сохрани нужные правки отдельно и открой приложение заново."
                 : "Сохранение отключено. Исходный файл остался без изменений."))
          .font(.system(size: 13)).foregroundStyle(UI.muted).lineLimit(2)
      }
      Spacer(minLength: 8)
      if library.externalChange || library.needsRecovery || library.exportName != nil {
        Button("Сохранить копию…") { chooseCopy() }.buttonStyle(Pill())
      } else if let file = library.url {
        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }.buttonStyle(Pill())
      }
    }
    .padding(.horizontal, 20).frame(height: 70)
    .background(UI.paper).overlay(alignment: .top) { Rule() }
  }

  private func chooseCopy() {
    guard let window = library.window else { return }
    let panel = library.recoveryPanel()
    panel.beginSheetModal(for: window) { response in
      guard response == .OK, let url = panel.url else { return }
      do {
        try library.exportUnsaved(to: url)
        error = nil
      } catch {
        self.error = "Не удалось записать копию. Выбери другое имя или папку."
      }
    }
  }
}

struct Root: View {
  @Environment(Library.self) var library
  @Environment(Layers.self) var layers
  #if GALLERY
    @State var rail: Double = 0
  #elseif UITEST
    @AppStorage("testSidebar." + TestSession.runID.uuidString) var rail: Double = 0
  #else
    @AppStorage("sidebarWidth") var rail: Double = 0
  #endif
  @State var initial: Double?
  @Environment(\.accessibilityReduceMotion) var reduced
  @Environment(Model.self) var m
  @State var split: CGFloat = 0.53
  @State var start: CGFloat?
  var body: some View {
    GeometryReader { g in
      let cap = min(460, g.size.width - (m.right ? 790 : 440))
      let left = max(240, min(cap, rail == 0 ? max(248, (g.size.width * 0.211).rounded()) : rail))
      let nav = m.side && !m.expanded && (m.material != nil || !m.right || g.size.width >= 1090)
      let width = g.size.width - (nav ? left + 0.6 : 0)
      let inspector = min(width - 397, max(385, (width * split).rounded()))
      ZStack {
        if m.settings {
          Preferences(width: left, compact: g.size.height < 738)
        } else {
          HStack(spacing: 0) {
            if nav {
              Sidebar().frame(width: left).transition(
                .move(edge: .leading).combined(with: .opacity))
              Border()
            }
            if let target = m.material {
              Materials(target: target, nav: nav)
            } else if !m.expanded {
              Group { if m.inbox { Inbox(nav: nav) } else { Chat(nav: nav) } }.frame(
                maxWidth: .infinity, maxHeight: .infinity)
            }
            if m.right && m.material == nil {
              if !m.expanded { Border() }
              Inspector().frame(width: m.expanded ? width : inspector).transition(
                .move(edge: .trailing).combined(with: .opacity))
            }
          }
          .animation(reduced ? nil : .easeInOut(duration: 0.17), value: m.side)
          .animation(reduced ? nil : .easeInOut(duration: 0.17), value: m.right)
          .animation(reduced ? nil : .easeOut(duration: 0.16), value: m.inbox)
          .overlay {
            if nav {
              SplitGrip(
                onStart: { initial = left },
                onDelta: { dx in rail = min(cap, max(240, (initial ?? left) + dx)) },
                reset: { rail = 0 }
              )
              .frame(width: 10, height: g.size.height)
              .position(x: left, y: g.size.height / 2)
            }
            if m.material == nil && m.right && !m.expanded {
              SplitGrip(
                onStart: { start = split },
                onDelta: { dx in split = min(0.67, max(0.33, (start ?? split) - dx / width)) },
                reset: { split = 0.53 }
              )
              .frame(width: 10, height: g.size.height)
              .position(x: g.size.width - inspector - 0.3, y: g.size.height / 2)
            }
          }
          .allowsHitTesting(!m.search)
          .focusSection()
          .accessibilityHidden(m.search)
          if m.search { Palette().zIndex(3).transition(.opacity) }
        }
      }
      .overlayPreferenceValue(ComposerBounds.self) { composer in
        Overlays(railWidth: nav && !m.settings ? left : 0, composer: composer)
      }
      .coordinateSpace(name: "workspace")
      .animation(reduced ? nil : .easeOut(duration: 0.15), value: m.search)
      .onChange(of: m.search) { _, search in
        layers.dismiss()
        if search { library.window?.makeFirstResponder(nil) }
      }
      .onChange(of: m.settings) { _, _ in layers.dismiss() }.onChange(of: m.inbox) { _, _ in
        layers.dismiss()
      }
      .onDisappear { layers.dismiss() }
      .frame(width: g.size.width, height: g.size.height)
      .onChange(of: g.size.width < 1090, initial: true) { _, small in m.compact = small }
      .background(UI.paper)
    }
    .padding(.bottom, library.blocked ? 70 : 0)
    .overlay(alignment: .bottom) { if library.blocked { WorkspaceSaveNotice() } }
    .font(.system(size: 14)).buttonStyle(Press())
    .disabled(library.creating || m.modal).accessibilityHidden(library.creating || m.modal)
    .overlay { Dialogs().environment(m).environment(library) }
    .alert(
      "Голос",
      isPresented: Binding(
        get: { !m.warning.isEmpty || (!library.blocked && !library.saveError.isEmpty) },
        set: { _ in
          m.warning = ""
          library.saveError = ""
        })
    ) {
      Button("Понятно") {}
    } message: {
      Text(m.warning.isEmpty ? library.saveError : m.warning)
    }
    .onExitCommand {
      if layers.menu != nil {
        layers.dismiss()
      } else if m.search {
        m.search = false
      } else if m.settings {
        if DictationPreferences.cancelShortcutCapture() { return }
        m.closePreferences()
      } else if m.material != nil {
        m.material = nil
      } else if m.cancelEditor() {
        return
      } else if m.runReturn != nil {
        m.returnToRun()
      } else if m.expanded {
        m.expanded = false
      } else {
        NSApp.keyWindow?.makeFirstResponder(nil)
      }
    }
  }
}
struct Sidebar: View {
  @Environment(\.recordContent) private var records
  @Environment(Model.self) var m
  @Environment(Library.self) var library
  var body: some View {
    @Bindable var m = m
    VStack(spacing: 0) {
      HStack(spacing: 5) {
        Color.clear.frame(width: 75)
        Icon("sidebar.left", "Скрыть меню") { m.sidebar() }
        Spacer(minLength: 0)
        Icon("chevron.left", "Назад", 12) { m.back() }.disabled(m.history.count < 2 && !m.inbox && m.material == nil && m.runReturn == nil)
        Icon("chevron.right", "Вперёд", 12) { m.forward() }.disabled(m.future.isEmpty)
      }.foregroundStyle(UI.muted).padding(.horizontal, 10).frame(height: UI.bar)
        .background(Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()))
      HStack {
        BrandMark()
        Text("Голос").font(.system(size: 19, weight: .semibold))
        Spacer(minLength: 0)
        Icon("magnifyingglass", "Поиск   ⌘K") { m.search = true }.foregroundStyle(UI.muted)
      }.padding(.leading, 16).padding(.trailing, 9).frame(height: 45)
      VStack(spacing: 1) {
        row("square.and.pencil", "Новый чат") { m.newChat() }
        let unread = library.unread
        row("tray", "Входящие", unread > 0 ? String(unread) : "") {
          m.material = nil
          m.inbox = true
          m.expanded = false
        }.background(m.inbox ? UI.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
        row(
          "checklist", "Задачи проекта",
          "Открыто " + String(m.work.filter { $0.stage != .done }.count)
        ) {
          m.open(.tasks)
        }
        row("books.vertical", "Источники") { m.open(.files) }
        row("waveform", "Встречи") { m.meetingsList() }


      }.padding(.horizontal, 8).padding(.vertical, 9)
      Rule()
      ScrollView {
        VStack(alignment: .leading, spacing: 1) {
          HStack {
            Text("Проекты").foregroundStyle(UI.muted).fontWeight(.medium)
            Spacer()
            Icon("plus", "Создать проект   ⇧⌘P", 15) { library.creating = true }
          }.padding(.leading, 8).padding(.top, 12).padding(.bottom, 3)
          ForEach(Array(library.projects.enumerated()), id: \.element.uid) { idx, p in
            ProjectRow(index: idx, project: p)
          }
          if !library.archived.isEmpty {
            Popup("Архив проектов") {
              HStack(spacing: 8) {
                Glyph("archivebox", 16)
                Text("Архив проектов")
                Spacer()
                Text("\(library.archived.count)")
              }.foregroundStyle(UI.muted).padding(.horizontal, 8).frame(height: 31).hover()
            } items: {
              Text("Вернуть проект").foregroundStyle(UI.muted).padding(8)
              ScrollView {
                VStack(spacing: 1) {
                  ForEach(library.archived, id: \.uid) { p in
                    OptionRow("folder", library.projectLabel(p)) { library.restoreProject(p) }
                  }
                }
              }.frame(height: min(320, CGFloat(library.archived.count) * 32))
            }
          }
          if m.showTasks {
            Text("Открытые задачи").foregroundStyle(UI.muted).fontWeight(.medium).padding(
              .horizontal, 8
            ).padding(.top, 24).padding(.bottom, 9)
            ForEach(m.work.indices, id: \.self) { i in
              let t = m.work[i]
              if t.stage != .done {
                Button {
                  m.select(i)
                } label: {
                  HStack(spacing: 9) {
                    Image(systemName: t.stage.icon).font(.system(size: 13)).foregroundStyle(
                      UI.muted
                    ).frame(width: 15)
                    Text(t.name).lineLimit(1)
                    Spacer(minLength: 0)
                  }.frame(height: 31).padding(.horizontal, 8).hover()
                }.help(t.name).contextMenu {
                  Button("Удалить задачу", role: .destructive) { m.removal = .task(t.id) }
                }
              }
            }
            row("plus", "Новая задача") { m.newTask() }.foregroundStyle(UI.muted)
          }
        }.padding(.horizontal, 8)
      }
      HStack {
        Popup("На этом Mac", width: 244) {
          HStack(spacing: 7) {
            Glyph("person", 12).foregroundStyle(.white).frame(width: 20, height: 20).background(.blue, in: Circle())
            Text("На этом Mac").foregroundStyle(UI.muted)
            Spacer()
          }.padding(.horizontal, 8).frame(height: 32)
        } items: {
          MenuTitle("Локальные данные")
          Text("Чаты, задачи и индекс хранятся на этом Mac. Доступ к облаку настраивается для каждого проекта.")
            .foregroundStyle(UI.muted).fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2).padding(.horizontal, 9).padding(.bottom, 8)
          Rule().padding(.vertical, 5)
          OptionRow("internaldrive", "Хранилище") { WorkspaceAction.preferences(.storage) }
          OptionRow("lock", "Конфиденциальность") { WorkspaceAction.preferences(.privacy) }
        }
        Icon("gearshape", "Настройки   ⌘,") { m.settings = true }.foregroundStyle(UI.muted)
      }.padding(8)
    }.background(UI.rail)
  }
  func row(_ icon: String, _ text: String, _ count: String = "", _ action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      HStack(spacing: 6) {
        Glyph(icon, 16).frame(width: 15)
        Text(text).lineLimit(1).minimumScaleFactor(0.89)
        Spacer(minLength: 1)
        Text(count).lineLimit(1).minimumScaleFactor(0.9).foregroundStyle(UI.muted).font(
          .system(size: 13))
      }.padding(.horizontal, 8).frame(height: 31).hover()
    }
  }
}

struct SplitGrip: NSViewRepresentable {
  let onStart: () -> Void
  let onDelta: (CGFloat) -> Void
  let reset: () -> Void
  final class Handle: NSView {
    var grip: SplitGrip?
    var origin: CGFloat = 0
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {
      origin = event.locationInWindow.x
      if event.clickCount == 2 { grip?.reset() } else { grip?.onStart() }
    }
    override func mouseDragged(with event: NSEvent) {
      grip?.onDelta(event.locationInWindow.x - origin)
    }
  }
  func makeNSView(context: Context) -> Handle { Handle() }
  func updateNSView(_ v: Handle, context: Context) { v.grip = self }
}
