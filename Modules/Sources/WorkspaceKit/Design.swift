import AppKit
import DictationKit
import SwiftUI

struct Press: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.64 : 1).scaleEffect(
      configuration.isPressed ? 0.975 : 1
    ).animation(.easeOut(duration: 0.105), value: configuration.isPressed)
  }
}
@MainActor @Observable final class Layers {
  private var keyboardMonitor: Any?
  func installDismissal(for window: NSWindow, library: Library) {
    if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
    keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak self, weak window, weak library] event in
      guard let self, let window, event.window === window, event.keyCode == 53,
        window.attachedSheet == nil
      else { return event }
      if self.menu != nil {
        self.dismiss()
        return nil
      }
      guard let model = library?.m else { return event }
      if library?.busy == true { return nil }
      if library?.creating == true || model.modal {
        library?.creating = false
        model.dismissModal()
        return nil
      }
      if model.search {
        model.search = false
        return nil
      }
      if model.settings {
        if DictationPreferences.cancelShortcutCapture() { return nil }
        model.closePreferences()
        return nil
      }
      if model.material != nil && !(window.firstResponder is NSTextView) { model.material = nil; return nil }
      if model.cancelEditor() { return nil }
      if model.runReturn != nil && !(window.firstResponder is NSTextView) {
        model.returnToRun()
        return nil
      }
      if model.expanded && !(window.firstResponder is NSTextView) {
        model.expanded = false
        return nil
      }
      return event
    }
  }
  var anchor = CGRect.zero
  var current: UUID?
  var menu: AnyView?
  var hint: String?
  var hovered: UUID?
  var tipRect = CGRect.zero
  func menuCenter(size: CGSize, window: CGSize, composer: CGRect = .zero) -> CGPoint {
    let inComposer = composer.contains(CGPoint(x: anchor.midX, y: anchor.midY))
    let below = !inComposer && anchor.maxY + size.height + 8 < window.height
    let top = below ? anchor.maxY + 5 : (inComposer ? composer.minY - 7 : anchor.minY - 5) - size.height
    let alignInside = inComposer && composer.width >= size.width
    let left = alignInside ? max(composer.minX, 8) : 8
    let right = alignInside ? min(composer.maxX, window.width - 8) : window.width - 8
    return CGPoint(
      x: max(8, min(right - size.width, max(left, anchor.minX))) + size.width / 2,
      y: max(8, min(window.height - size.height - 8, top)) + size.height / 2)
  }
  func tipPoint(for rect: CGRect, width: CGFloat, window: CGFloat, rail: CGFloat, composer: CGRect = .zero) -> CGPoint {
    let inComposer = composer.contains(CGPoint(x: rect.midX, y: rect.midY))
    if rail > 0 && rect.midX < rail && rect.midY < 90 {
      if rect.midY < 38 && rect.midX < 125 {
        return CGPoint(x: min(rail - width / 2 - 5, rect.maxX + width / 2 + 5), y: rect.midY + 1)
      }
      if rect.midY > 38 { return CGPoint(x: rail - width / 2 - 6, y: rect.maxY + 20) }
    }
    let left = inComposer ? composer.minX : 0
    let right = inComposer ? composer.maxX : (rect.midX < rail ? rail : window)
    let top = inComposer ? composer.minY : rect.minY
    return CGPoint(
      x: max(left + width / 2 + 5, min(right - width / 2 - 5, rect.midX)),
      y: top > 46 ? top - 22 : rect.maxY + 22)
  }
  var timer: Task<Void, Never>?
  func hideTip() {
    timer?.cancel()
    hint = nil
    hovered = nil
  }
  func dismiss() {
    menu = nil
    current = nil
    hideTip()
  }
  func tooltip(_ id: UUID, _ text: String, _ frame: CGRect, _ active: Bool) {
    #if UITEST
      TestSession.trace((active ? "enter " : "leave ") + text)
    #endif
    if !active {
      if hovered == id { hideTip() }
      return
    }
    guard menu == nil, !text.isEmpty else { return }
    hideTip()
    hovered = id
    timer = Task {
      do { try await Task.sleep(for: .milliseconds(380)) } catch { return }
      guard hovered == id else { return }
      tipRect = frame
      hint = text
      #if UITEST
        TestSession.trace("show " + text)
      #endif
    }
  }
}
struct Tip: ViewModifier {
  @Environment(Layers.self) var layers
  @State var id = UUID()
  @State var rect = CGRect.zero
  let name: String
  func body(content: Content) -> some View {
    content.onGeometryChange(for: CGRect.self) {
      $0.frame(in: .named("workspace"))
    } action: {
      rect = $0
    }
    .liveHover { layers.tooltip(id, name, rect, $0) }
    #if GALLERY || (DEBUG && SWIFT_PACKAGE)
      .onReceive(NotificationCenter.default.publisher(for: .init("TestHover"))) { note in
        #if !GALLERY
        guard note.userInfo?["layers"] as? Layers === layers else { return }
        #endif
        if name == note.object as? String && rect.minX < 400 {
          layers.tooltip(id, name, rect, true)
        }
      }
    #endif
    .onDisappear { if layers.hovered == id { layers.hideTip() } }
    .accessibilityHint(name)
  }
}
extension View { func tip(_ text: String) -> some View { modifier(Tip(name: text)) } }
/// Derive the exclusion area from the visible chat in this layout pass. A
/// departing chat can otherwise clear the frame measured by its replacement.
struct ComposerBounds: PreferenceKey {
  static var defaultValue: Anchor<CGRect>? { nil }
  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = nextValue() ?? value
  }
}

/// Keep one full menu row in common between pages, even between two scroll controls.
struct ComposerMenuViewport: Equatable {
  let top: CGFloat
  let height: CGFloat
  let content: CGFloat

  static let control: CGFloat = 16
  static let fade: CGFloat = 4
  var maximum: CGFloat { max(0, content - height) }
  var above: Bool { top > 0.5 }
  var below: Bool { top + 0.5 < maximum }
  func page(down: Bool) -> CGFloat {
    let stride = max(1, height - 2 * (Self.control + Self.fade) - 27)
    return min(maximum, max(0, top + (down ? stride : -stride)))
  }
}

private struct ScrollingComposerMenu: View {
  let menu: AnyView
  let height: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var position = ScrollPosition(edge: .top)
  @State private var viewport = ComposerMenuViewport(top: 0, height: 0, content: 1)

  private func scrollControl(down: Bool) -> some View {
    Button {
      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
        position.scrollTo(y: viewport.page(down: down))
      }
    } label: {
      Glyph("chevron.down", 12).rotationEffect(.degrees(down ? 0 : 180))
        .foregroundStyle(UI.muted)
        .frame(maxWidth: .infinity).frame(height: ComposerMenuViewport.control)
        .contentShape(Rectangle()).hover(false, 6)
    }
    .buttonStyle(Press())
    .accessibilityLabel(down ? "Прокрутить меню вниз" : "Прокрутить меню вверх")
  }

  var body: some View {
    ScrollView {
      menu.controlSize(.small).fixedSize(horizontal: false, vertical: true)
    }
    .fixedSize(horizontal: true, vertical: false).frame(height: height)
    .scrollPosition($position)
    .onScrollGeometryChange(for: ComposerMenuViewport.self) { geometry in
      .init(top: geometry.visibleRect.minY, height: geometry.containerSize.height,
            content: geometry.contentSize.height)
    } action: { _, newValue in viewport = newValue }
    .mask {
      VStack(spacing: 0) {
        if viewport.above {
          Color.clear.frame(height: ComposerMenuViewport.control)
          LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: ComposerMenuViewport.fade)
        }
        Color.black
        if viewport.below {
          LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: ComposerMenuViewport.fade)
          Color.clear.frame(height: ComposerMenuViewport.control)
        }
      }
    }
    .overlay(alignment: .top) { if viewport.above { scrollControl(down: false) } }
    .overlay(alignment: .bottom) { if viewport.below { scrollControl(down: true) } }
  }
}

struct Overlays: View {
  let railWidth: CGFloat
  var composer: Anchor<CGRect>? = nil
  @Environment(Layers.self) var layers
  /// A six-line draft with files and an inbox notice can take half the
  /// window. Keep the chat header and the whole draft outside the menu.
  @ViewBuilder private func popover(_ menu: AnyView, input: CGRect) -> some View {
    if input.contains(CGPoint(x: layers.anchor.midX, y: layers.anchor.midY)) {
      let available = max(76, input.minY - UI.bar - 7 - 12)
      ViewThatFits(in: .vertical) {
        menu.fixedSize(horizontal: false, vertical: true)
        menu.controlSize(.small).fixedSize(horizontal: false, vertical: true)
        ScrollingComposerMenu(menu: menu, height: available)
      }.frame(maxHeight: available).fixedSize(horizontal: false, vertical: true)
    } else {
      menu.fixedSize(horizontal: false, vertical: true)
    }
  }

  @State var bounds = CGSize(width: 240, height: 160)
  var body: some View {
    GeometryReader { proxy in
      let inputFrame = composer.map { proxy[$0] } ?? .zero
      if let menu = layers.menu {
        Color.black.opacity(0.001).contentShape(Rectangle()).onTapGesture { layers.dismiss() }
        popover(menu, input: inputFrame).padding(6)
          .background(UI.paper, in: RoundedRectangle(cornerRadius: 15)).overlay(
            RoundedRectangle(cornerRadius: 15).stroke(UI.line, lineWidth: 0.7)
          ).shadow(color: .black.opacity(0.13), radius: 16, y: 6)
          .onGeometryChange(for: CGSize.self) {
            $0.size
          } action: {
            bounds = $0
          }
          .position(layers.menuCenter(size: bounds, window: proxy.size, composer: inputFrame))
          .transition(.opacity)
      } else if let hint = layers.hint {
        let r = layers.tipRect
        let w =
          ceil(
            (hint as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width)
          + 36
        Text(hint).font(.system(size: 13)).foregroundStyle(.white).fixedSize().padding(
          .horizontal, 13
        ).padding(.vertical, 7).background(Color(white: 0.115), in: Capsule()).shadow(
          color: .black.opacity(0.16), radius: 8, y: 3
        )
        .position(layers.tipPoint(for: r, width: w, window: proxy.size.width, rail: railWidth, composer: inputFrame))
        .allowsHitTesting(false)
      }
    }
    .allowsHitTesting(layers.menu != nil)
    .animation(.easeOut(duration: 0.13), value: layers.current)
    .animation(.easeOut(duration: 0.12), value: layers.hint)
  }
}
struct Popup<Caption: View, Items: View>: View {
  @Environment(Layers.self) var layers
  @State var id = UUID()
  @State var frame = CGRect.zero
  let name: String
  let width: CGFloat
  let caption: Caption
  let items: () -> Items
  init(
    _ name: String, width: CGFloat = 238, @ViewBuilder caption: () -> Caption,
    @ViewBuilder items: @escaping () -> Items
  ) {
    self.name = name
    self.width = width
    self.caption = caption()
    self.items = items
  }
  private func present() {
    layers.hideTip()
    layers.anchor = frame
    layers.current = id
    layers.menu = AnyView(
      VStack(alignment: .leading, spacing: 1) { items() }.font(.system(size: 13.5)).frame(
        width: width))
  }
  var body: some View {
    Button {
      if layers.current == id { layers.dismiss() }
      else { present() }
    } label: {
      caption.contentShape(Rectangle())
    }.hover(layers.current == id).tip(name).accessibilityLabel(name)
      .onGeometryChange(for: CGRect.self) {
        $0.frame(in: .named("workspace"))
      } action: {
        frame = $0
        if layers.current == id { layers.anchor = frame }
      }
      #if GALLERY || (DEBUG && SWIFT_PACKAGE)
        .onReceive(NotificationCenter.default.publisher(for: .init("TestPopup"))) { event in
          #if !GALLERY
          guard event.userInfo?["layers"] as? Layers === layers else { return }
          #endif
          guard event.object as? String == name else { return }
          present()
        }
      #endif
  }
}
/// Share the workspace menu, keyboard dismissal and hover states with embedded panes.
public struct WorkspaceChoice<Value: Hashable>: View {
  @Environment(Layers.self) private var layers: Layers?
  private let title: String
  @Binding private var selection: Value
  private let choices: [Value]
  private let width: CGFloat
  private let label: (Value) -> String
  public init(_ title: String, selection: Binding<Value>, choices: [Value], width: CGFloat = 252, label: @escaping (Value) -> String) {
    self.width = width
    self.title = title
    _selection = selection
    self.choices = choices
    self.label = label
  }
  private var caption: some View {
    HStack(spacing: 7) {
      Text(label(selection)).lineLimit(1)
      Glyph("chevron.down", 11)
    }.padding(.horizontal, 10).padding(.vertical, 6).background(UI.faint, in: Capsule())
  }
  public var body: some View {
    if layers == nil {
      // Standalone settings and document hosts have no workspace overlay.
      Menu {
        Picker(title, selection: $selection) {
          ForEach(choices, id: \.self) { value in Text(label(value)).tag(value) }
        }.pickerStyle(.inline)
      } label: { caption }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title).accessibilityValue(label(selection))
    } else {
      workspacePopup
    }
  }
  private var workspacePopup: some View {
    Popup(title, width: width) { caption } items: {
      if choices.count > 8 {
        ScrollView { LazyVStack(spacing: 1) { rows }.padding(.trailing, 10) }
          .frame(height: 244)
      } else {
        rows
      }
    }.buttonStyle(Press()).accessibilityValue(label(selection))
  }
  private var rows: some View {
    ForEach(choices, id: \.self) { value in
      OptionRow("", label(value), value == selection ? "✓" : "") { selection = value }
        .accessibilityAddTraits(value == selection ? .isSelected : [])
    }
  }
}
struct OptionRow: View {
  @Environment(\.controlSize) private var size
  @Environment(\.isEnabled) private var enabled
  @Environment(Layers.self) var layers
  var icon: String, name: String, key: String, action: () -> Void
  init(_ icon: String, _ name: String, _ key: String = "", _ action: @escaping () -> Void) {
    self.icon = icon
    self.name = name
    self.key = key
    self.action = action
  }
  var body: some View {
    Button {
      layers.dismiss()
      action()
    } label: {
      HStack(spacing: 9) {
        if !icon.isEmpty { Glyph(icon, 16).foregroundStyle(UI.muted) }
        Text(name).lineLimit(1)
        Spacer(minLength: 4)
        if key == "✓" {
          Glyph("checkmark", 14)
        } else {
          Text(key).foregroundStyle(UI.muted).font(.system(size: 12.5))
        }
      }.frame(height: size == .small ? 26 : 30).padding(.horizontal, 9).hover()
    }.opacity(enabled ? 1 : 0.45).accessibilityLabel(name)
  }
}
struct MenuTitle: View {
  @Environment(\.controlSize) private var size
  var name: String
  init(_ name: String) { self.name = name }
  var body: some View {
    Text(name).font(.system(size: 12.5)).foregroundStyle(UI.muted).padding(.horizontal, 9)
      .padding(.vertical, size == .small ? 3 : 6)
  }
}
struct Choice<Content: View>: View {
  let name: String
  let choices: [String]
  @Binding var value: String
  let content: Content
  init(
    _ name: String, _ choices: [String], value: Binding<String>, @ViewBuilder content: () -> Content
  ) {
    self.name = name
    self.choices = choices
    _value = value
    self.content = content()
  }
  var body: some View {
    Popup(name, width: 198) {
      HStack(spacing: 6) {
        content
        Glyph("chevron.down", 11).foregroundStyle(UI.muted)
      }.padding(.horizontal, 6).frame(height: 28)
    } items: {
      MenuTitle(name)
      ForEach(choices, id: \.self) { item in
        OptionRow("", item, item == value ? "✓" : "") { value = item }
      }
    }.accessibilityValue(value)
  }
}
