import WorkspaceKit
import DictationKit
import AppKit

/// Значок в строке меню: строка статуса, динамический Старт/Стоп, открытие окна, выход.
/// Во время записи рядом со знаком появляется таймер.
@MainActor
final class MenuBarController: NSObject {
    private let onQuestion: (() -> Void)?
    private(set) var actionsMenu: NSMenu?
    @objc private func statusClick(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showActions()
        } else {
            onQuestion?()
        }
    }

    private func showActions() {
        actionsMenu?.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func voiceSettings() { DictationFeature.shared.settings() }
    private(set) var statusItem: NSStatusItem?
    private var statusLineItem: NSMenuItem?
    private var startStopItem: NSMenuItem?
    private var tracksItem: NSMenuItem?
    private var detectionItem: NSMenuItem?
    private let target: MenuBarTarget

    init(onToggleRecording: @escaping () -> Void,
         onOpenWindow: @escaping () -> Void,
         onQuit: @escaping () -> Void,
         onQuestion: (() -> Void)? = nil) {
        self.onQuestion = onQuestion
        self.target = MenuBarTarget(toggle: onToggleRecording, open: onOpenWindow, quit: onQuit)
    }

    func install() {
        if let statusItem {
            statusItem.isVisible = true
            return
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "GolosMainStatus"
        item.isVisible = true
        item.button?.image = Self.statusIcon()
        item.button?.setAccessibilityLabel("Голос")
        let menu = makeMenu()
        actionsMenu = menu
        if onQuestion != nil {
            WorkspaceStatus.item = item
            WorkspaceStatus.actions = { [weak self] in self?.showActions() }
            item.button?.target = self
            item.button?.action = #selector(statusClick(_:))
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        } else {
            item.menu = menu
        }
        statusItem = item
        render(.from(live: nil, now: Date()))
    }

    func uninstall() {
        if let statusItem, WorkspaceStatus.item === statusItem {
            WorkspaceStatus.actions = nil
            WorkspaceStatus.item = nil
        }
        actionsMenu = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    /// Контурная версия G. Упрощённый хвост и раздельные штрихи сохраняют
    /// силуэт логотипа при 1×. Цвет задаёт сама строка меню через template.
    static func statusIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 19, height: 19), flipped: true) { _ in
            let outline = NSBezierPath()
            outline.lineWidth = 1.45
            outline.lineCapStyle = .round
            outline.lineJoinStyle = .round
            outline.move(to: .init(x: 4.9, y: 14.25))
            outline.curve(to: .init(x: 1.65, y: 8.6),
                          controlPoint1: .init(x: 1.95, y: 13.6), controlPoint2: .init(x: 0.9, y: 11.65))
            outline.curve(to: .init(x: 9.9, y: 1.75),
                          controlPoint1: .init(x: 2.8, y: 4.0), controlPoint2: .init(x: 5.6, y: 2.0))
            outline.line(to: .init(x: 14.0, y: 1.5))
            outline.curve(to: .init(x: 17.1, y: 6.05),
                          controlPoint1: .init(x: 17.15, y: 1.25), controlPoint2: .init(x: 18.0, y: 3.4))
            outline.curve(to: .init(x: 15.35, y: 7.5),
                          controlPoint1: .init(x: 16.8, y: 7.0), controlPoint2: .init(x: 16.25, y: 7.5))
            outline.line(to: .init(x: 9.3, y: 7.6))
            outline.curve(to: .init(x: 8.6, y: 12.25),
                          controlPoint1: .init(x: 6.0, y: 7.6), controlPoint2: .init(x: 5.6, y: 12.25))
            outline.line(to: .init(x: 12.0, y: 12.25))
            outline.line(to: .init(x: 12.9, y: 9.95))
            outline.line(to: .init(x: 17.45, y: 9.95))
            outline.curve(to: .init(x: 12.15, y: 14.65),
                          controlPoint1: .init(x: 16.65, y: 13.2), controlPoint2: .init(x: 15.2, y: 14.65))
            outline.line(to: .init(x: 8.0, y: 14.65))
            outline.line(to: .init(x: 3.2, y: 17.75))
            outline.close()
            NSColor.black.setStroke()
            outline.move(to: .init(x: 12.9, y: 9.95))
            outline.line(to: .init(x: 10.0, y: 9.95))
            outline.stroke()

            let voice = NSBezierPath()
            voice.lineCapStyle = .round
            voice.lineWidth = 1.65
            voice.move(to: .init(x: 9.15, y: 5.45))
            voice.line(to: .init(x: 9.5, y: 4.35))
            voice.move(to: .init(x: 12.35, y: 5.4))
            voice.line(to: .init(x: 12.95, y: 3.55))
            voice.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Голос"
        return image
    }

    func render(_ model: MenuBarModel) {
        detectionItem?.title = model.detectionLine
        detectionItem?.isHidden = model.detectionLine.isEmpty || model.detectionLine == model.statusLine
        statusLineItem?.title = model.statusLine
        startStopItem?.title = model.startStopTitle
        startStopItem?.isEnabled = model.canToggle
        tracksItem?.title = model.tracksLine
        tracksItem?.isHidden = model.tracksLine.isEmpty
        if onQuestion != nil {
            // Keep capture details while starting, recording, stopping or reporting an error.
            let idle = model.buttonTitle.isEmpty
            statusLineItem?.isHidden = idle
            detectionItem?.isHidden = idle || model.detectionLine.isEmpty || model.detectionLine == model.statusLine
            startStopItem?.title = idle ? "Записать встречу" : model.startStopTitle
        }
        guard let btn = statusItem?.button else { return }
        let iconOnly = model.buttonTitle.isEmpty
        let length = iconOnly ? NSStatusItem.squareLength : NSStatusItem.variableLength
        if statusItem?.length != length { statusItem?.length = length }
        // NSStatusBarButton сбрасывает imagePosition при изменении title.
        let title = iconOnly ? "" : " \(model.buttonTitle)"
        if btn.title != title { btn.title = title }
        btn.imagePosition = iconOnly ? .imageOnly : .imageLeading
        btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        if onQuestion != nil && iconOnly {
            let hint = "Голос · Быстрый вопрос. Правый клик — действия"
            btn.toolTip = model.detectionLine.isEmpty ? hint : hint + "\n" + model.detectionLine
        } else {
            btn.toolTip = "Голос · " + model.statusLine
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let status = NSMenuItem(title: "Автодетект активен", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status); statusLineItem = status
        let tracks = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        tracks.isEnabled = false
        menu.addItem(tracks); tracksItem = tracks
        let detection = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        detection.isEnabled = false
        menu.addItem(detection); detectionItem = detection

        let toggle = NSMenuItem(title: "Начать запись",
                                action: #selector(MenuBarTarget.toggle(_:)), keyEquivalent: "")
        toggle.target = target
        startStopItem = toggle
        let open = NSMenuItem(title: "Открыть Голос",
                              action: #selector(MenuBarTarget.open(_:)), keyEquivalent: "")
        open.target = target

        if onQuestion != nil {
            let voice = NSMenuItem(title: "Настройки диктовки…", action: #selector(voiceSettings), keyEquivalent: "")
            voice.target = self
            for (item, symbol) in [(open, "macwindow"), (voice, "mic"), (toggle, "waveform")] {
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                menu.addItem(item)
            }
        } else {
            menu.addItem(.separator())
            menu.addItem(toggle)
            menu.addItem(open)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Выйти",
                              action: #selector(MenuBarTarget.quit(_:)), keyEquivalent: "q")
        quit.target = target; quit.isEnabled = true
        menu.addItem(quit)

        return menu
    }
}
