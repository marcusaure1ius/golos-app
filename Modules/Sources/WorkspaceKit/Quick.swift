import AppKit
import SwiftUI

/// The application owns the only status item. This panel borrows its anchor
/// without installing another item or changing its glyph during expansion.
@MainActor public enum WorkspaceStatus {
  public static weak var item: NSStatusItem?
  public static var actions: (() -> Void)?
}

struct QuickPanel: View {
  @Environment(Library.self) var library
  @FocusState var focus: Bool
  var body: some View {
    @Bindable var quick = library.quick!
    let m = library.m
    let thread = m.threads[m.current]
    VStack(spacing: 10) {
      HStack(spacing: 4) {
        BrandMark()
        Text("Голос").font(.system(size: 14, weight: .semibold))
        Spacer(minLength: 4)
        if let actions = WorkspaceStatus.actions {
          Icon("ellipsis", "Действия Голоса") { actions() }
        }
        Icon("xmark", "Закрыть") { quick.close() }
      }.padding(.horizontal, 3).frame(height: 28)
        .overlay {
          Capsule().fill(UI.muted.opacity(0.45)).frame(width: 34, height: 4)
            .frame(width: 65, height: 26).contentShape(Rectangle())
            .help(quick.small ? "Потяни вниз, чтобы открыть переписку" : "Потяни вверх, чтобы свернуть")
            .accessibilityElement().accessibilityLabel("Переписка")
            .accessibilityAction(named: quick.small ? "Развернуть" : "Свернуть") { quick.resize(!quick.small) }
        }
      if quick.progress > 0 {
        VStack(spacing: 10) {
        HStack {
          Text(m.name).fontWeight(.medium)
          Spacer()
          Button("Открыть чат") { quick.reveal() }.foregroundStyle(UI.blue)
        }
        Rule()
        ScrollViewReader { reader in
          ScrollView {
            VStack(alignment: .leading, spacing: 14) {
              if !thread.question.isEmpty {
                question(thread.question)
                MarkdownAnswer(text: thread.answer)
                if thread.topic == 24 { sources(Model.decisionSources + [.init(.doc)]) }
              }
              ForEach(thread.messages) { msg in
                if !msg.files.isEmpty { sources(msg.files) }
                question(msg.question)
                if msg.status == .prepared {
                  Button("Проверить отправку в чате") { quick.reveal() }.buttonStyle(Pill())
                } else if msg.status?.pending == true {
                  ProgressView("Готовлю ответ…").controlSize(.small)
                } else {
                  MarkdownAnswer(text: m.displayedAnswer(msg))
                  if msg.proposedTitle != nil { ProposalAction(message: msg, quick: true, reveal: { quick.reveal() }) }
                  sources(msg.citations)
                  if let detail = msg.detail { Text(detail).foregroundStyle(UI.muted).font(.system(size: 12)) }
                }
              }
              if thread.messages.isEmpty && thread.question.isEmpty {
                Text("Спроси о задачах проекта.").foregroundStyle(UI.muted)
              }
              Color.clear.frame(height: 1).id("end")
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 17)
          }.onChange(of: thread.messages.last.map { $0.id.uuidString + ($0.status?.rawValue ?? "") }, initial: true) { _, _ in
            reader.scrollTo("end", anchor: .bottom)
          }
        }
        }.frame(maxHeight: .infinity, alignment: .top).clipped()
          .opacity(min(1, quick.progress * 4)).allowsHitTesting(quick.progress > 0.95)
      }
      if quick.voice.active {
        VoicePill(voice: quick.voice)
      } else if !quick.voice.hint.isEmpty {
        HStack(spacing: 6) {
          Text(quick.voice.hint).font(.system(size: 12)).lineLimit(3)
          Spacer(minLength: 0)
          Button("Настройки") { let page = quick.voice.settingsPage; quick.close(); WorkspaceAction.preferences(page) }.foregroundStyle(UI.blue)
          Icon("xmark", "Скрыть подсказку", 11) { quick.voice.cancel() }
        }.frame(height: 48).padding(.horizontal, 6)
      }
      HStack(spacing: 7) {
        Button {
          quick.reveal()
          m.open(.files)
        } label: {
          Glyph("plus", 17)
        }.help("Открыть источники проекта")
        TextField("Спроси Голос", text: $quick.input).focused($focus).textFieldStyle(.plain).font(
          .system(size: 15)
        ).disabled(quick.voice.active).onSubmit { quick.submit() }
        Icon(quick.voice.active ? "stop.fill" : "mic", quick.voice.active ? "Остановить диктовку" : "Голосовой ввод", 16) {
          if quick.voice.active { quick.voice.stop() } else { quick.voice.start(m, quick: true) }
        }.foregroundStyle(quick.voice.active ? Color.red : Color.primary).disabled(quick.voice.finishing)
        Button {
          if let active = m.responding { m.stopReply(active) } else { quick.submit() }
        } label: {
          Glyph(m.responding != nil ? "stop.fill" : "arrow.up", m.responding != nil ? 12 : 17).foregroundStyle(UI.paper).frame(width: 28, height: 28)
            .background(Color.primary.opacity(m.responding == nil && (quick.voice.active || quick.input.clean.isEmpty || m.importing || !m.hasAnswerScope) ? 0.34 : 1), in: Circle())
        }.disabled(m.responding == nil && (quick.voice.active || quick.input.clean.isEmpty || m.importing || !m.hasAnswerScope))
          .help(m.responding != nil ? "Остановить ответ" : "Отправить")
          .accessibilityLabel(m.responding != nil ? "Остановить ответ" : "Отправить")
      }.padding(.leading, 12).padding(.trailing, 7).frame(height: 43)
        .background(UI.faint, in: Capsule(style: .circular))
        .overlay(Capsule(style: .circular).strokeBorder(UI.line, lineWidth: 1))
    }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity).background(
      .regularMaterial, in: RoundedRectangle(cornerRadius: 27)
    ).clipShape(RoundedRectangle(cornerRadius: 27)).overlay(
      RoundedRectangle(cornerRadius: 27).stroke(UI.line)
    ).buttonStyle(Press())
      .coordinateSpace(name: "workspace")
      .overlay { Overlays(railWidth: 0) }
      .onReceive(NotificationCenter.default.publisher(for: .init("FocusQuick"))) { _ in focus = true
      }
      .onChange(of: quick.extra) { _, _ in quick.layout() }
      .onChange(of: m.uid) { _, _ in quick.voice.cancel() }
      .preferredColorScheme(m.preferred)
  }
  func sources(_ references: [Attachment]) -> some View {
    ForEach(Array(references.enumerated()), id: \.offset) { index, source in
      Button {
        library.quick?.reveal()
        library.m.view(source)
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          if references.count > 1 { Text("[\(index + 1)]").monospacedDigit() }
          Glyph(source.kind.icon, 14)
          Text(source.name).font(.system(size: 13)).multilineTextAlignment(.leading)
        }.foregroundStyle(UI.blue).padding(.vertical, 2).hover()
      }
    }
  }
  func question(_ text: String) -> some View {
    HStack {
      Spacer(minLength: 15)
      Text(text).padding(10).background(UI.faint, in: RoundedRectangle(cornerRadius: 14))
    }
  }
}
final class QuestionPanel: NSPanel {
  weak var owner: QuickController?
  private var startY: CGFloat?
  override func sendEvent(_ event: NSEvent) {
    guard let owner else { return super.sendEvent(event) }
    let point = event.locationInWindow
    let header = point.y >= frame.height - 44
    switch event.type {
    case .leftMouseDown where header && point.x < frame.width - 82:
      startY = convertPoint(toScreen: point).y
      owner.beginPull()
      return
    case .leftMouseDragged where startY != nil:
      if let startY { owner.pull(startY - convertPoint(toScreen: point).y) }
      return
    case .leftMouseUp where startY != nil:
      startY = nil
      owner.endPull()
      return
    case .scrollWheel where owner.scrolling || header || owner.small:
      let delta = event.scrollingDeltaY
      if !event.momentumPhase.isEmpty { return }
      if owner.scrolling || abs(delta) > abs(event.scrollingDeltaX) {
        owner.scroll(delta * (event.isDirectionInvertedFromDevice ? 1 : -1) * (event.hasPreciseScrollingDeltas ? 1 : 32),
                     ended: event.phase.contains(.ended) || event.phase.contains(.cancelled))
        return
      }
    default: break
    }
    super.sendEvent(event)
  }
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) {
    if let owner, !owner.small { owner.resize(true) } else { owner?.close() }
  }
}
@MainActor @Observable final class QuickController: NSObject {
  unowned var library: Library
  let voice = Voice()
  var extra: CGFloat { voice.active ? 46 : voice.hint.isEmpty ? 0 : 58 }
  var progress: CGFloat = 0
  var small: Bool { progress <= 0.001 }
  var scrolling = false
  private var initial: CGFloat = 0
  private var travel: CGFloat = 0
  private var animation: Task<Void, Never>?
  private var settle: Task<Void, Never>?
  private var showing: CGFloat = 1
  private var closing = false
  var input: String {
    get { library.m.quickDraft }
    set { library.m.quickDraft = newValue }
  }
  let layers = Layers()
  var status: NSStatusItem? { WorkspaceStatus.item }
  var window: NSPanel?
  private var localMonitor: Any?
  private var globalMonitor: Any?
  private func watch() {
    guard localMonitor == nil else { return }
    let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown)) {
      [weak self] event in
      guard let self, let panel = self.window, panel.isVisible else { return event }
      if event.type == .keyDown {
        if event.keyCode == 53 && event.window === panel {
          panel.cancelOperation(nil)
          return nil
        }
        return event
      }
      if event.window === panel || event.window?.parent === panel { return event }
      if let menu = self.status?.button?.window, event.window === menu { return event }
      if event.window?.level == .popUpMenu && NSApp.keyWindow === panel { return event }
      self.close()
      return event
    }
    globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.window?.isVisible == true else { return }
        if let frame = self.status?.button?.window?.frame, frame.contains(NSEvent.mouseLocation) {
          return
        }
        self.close()
      }
    }
  }
  private func stopWatching() {
    if let localMonitor {
      NSEvent.removeMonitor(localMonitor)
      self.localMonitor = nil
    }
    if let globalMonitor {
      NSEvent.removeMonitor(globalMonitor)
      self.globalMonitor = nil
    }
  }
  init(library: Library) { self.library = library }
  @objc func toggle() {
    if window?.isVisible == true && !closing {
      close()
      return
    }
    let w =
      window
      ?? QuestionPanel(
        contentRect: NSRect(x: 0, y: 0, width: 366, height: 122),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    if window == nil {
      w.level = .popUpMenu
      w.isOpaque = false
      w.backgroundColor = .clear
      w.hasShadow = true
      w.isFloatingPanel = true
      w.hidesOnDeactivate = false
      w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      let host = NSHostingView(rootView: QuickPanel().environment(library).environment(layers))
      host.sizingOptions = []
      w.contentView = host
      (w as? QuestionPanel)?.owner = self
      window = w
    }
    closing = false
    progress = 0
    showing = 0
    layout()
    w.makeKeyAndOrderFront(nil)
    animate(to: 0, visible: true, duration: 0.26)
    watch()
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: .init("FocusQuick"), object: nil)
    }
  }
  func beginPull() {
    animation?.cancel()
    settle?.cancel()
    initial = progress
    showing = 1
    travel = 0
  }
  func pull(_ delta: CGFloat) {
    travel = delta
    progress = min(1, max(0, initial + delta / 360))
    layout()
  }
  func endPull() {
    scrolling = false
    settle?.cancel()
    resize(abs(travel) > 38 ? travel < 0 : progress < 0.5)
  }
  func scroll(_ delta: CGFloat, ended: Bool) {
    if !scrolling {
      guard abs(delta) > 0, !closing else { return }
      beginPull()
      scrolling = true
    }
    pull(travel + delta)
    if ended { endPull(); return }
    settle?.cancel()
    settle = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
      self?.endPull()
    }
  }
  func resize(_ compact: Bool) {
    animate(to: compact ? 0 : 1, visible: true, duration: 0.24)
  }
  private func animate(to target: CGFloat, visible: Bool, duration: Double) {
    animation?.cancel()
    let from = progress, opacity = showing
    let start = ProcessInfo.processInfo.systemUptime
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    animation = Task { [weak self] in
      while let self, !Task.isCancelled {
        let t = reduced ? 1 : min(1, (ProcessInfo.processInfo.systemUptime - start) / duration)
        let eased = 1 - pow(1 - t, 3)
        progress = from + (target - from) * eased
        showing = opacity + ((visible ? 1 : 0) - opacity) * eased
        layout()
        if t >= 1 {
          if !visible {
            window?.orderOut(nil)
            // The hosted SwiftUI environment retains Library. It must not
            // keep a discarded project session alive after closing the panel.
            window?.contentView = nil
            window = nil
            progress = 0
          }
          return
        }
        try? await Task.sleep(for: .milliseconds(12))
      }
    }
  }
  func layout() {
    guard let w = window, let screen = status?.button?.window?.screen ?? NSScreen.main else { return }
    let area = screen.visibleFrame
    let x = status?.button?.window?.frame.midX ?? area.midX
    let base = 106 + extra
    let height = base + (min(650, area.height - 32) - base) * progress
    let offset = (1 - showing) * 22
    let frame = NSRect(x: min(area.maxX - 376, max(area.minX + 10, x - 183)),
      y: area.maxY - 5 - height + offset, width: 366, height: height)
    w.alphaValue = showing
    w.setFrame(frame.integral, display: true, animate: false)
  }
  func close() {
    stopWatching()
    settle?.cancel()
    scrolling = false
    voice.cancel()
    guard window?.isVisible == true else { return }
    closing = true
    animate(to: progress, visible: false, duration: 0.15)
  }
}
extension QuickController {
  func reveal() {
    close()
    library.m.material = nil
    library.m.settings = false
    library.m.inbox = false
    library.m.expanded = false
    library.m.search = false
    library.present()
  }
  func submit() {
    guard !voice.active, !input.clean.isEmpty, library.m.responding == nil, !library.m.importing,
          library.m.hasAnswerScope else { return }
    let m = library.m
    if !m.threads[m.current].draft.isEmpty || !m.threads[m.current].attachments.isEmpty {
      m.newChat()
    }
    m.threads[m.current].draft = input
    m.send(using: .local)
    if m.threads[m.current].draft.isEmpty { input = "" }
    resize(false)
  }
}
