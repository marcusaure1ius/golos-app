import AppKit
import ApplicationServices

/// Snapshot текущего состояния clipboard (все типы, не только строка).
struct ClipboardSnapshot {
    let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(_ pb: NSPasteboard) -> ClipboardSnapshot {
        var items: [[NSPasteboard.PasteboardType: Data]] = []
        guard let pbItems = pb.pasteboardItems else { return ClipboardSnapshot(items: []) }
        for item in pbItems {
            var typed: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    typed[type] = data
                }
            }
            items.append(typed)
        }
        return ClipboardSnapshot(items: items)
    }

    func restore(to pb: NSPasteboard) {
        pb.clearContents()
        var newItems: [NSPasteboardItem] = []
        for typed in items {
            let item = NSPasteboardItem()
            for (type, data) in typed {
                item.setData(data, forType: type)
            }
            newItems.append(item)
        }
        pb.writeObjects(newItems)
    }
}

final class ClipboardPasteInjector: TextInjector {
    @MainActor private var recipient: (pid_t, AXUIElement)?
    @MainActor private func focus() -> (pid_t, AXUIElement)? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(element,&pid) == .success, pid == app.processIdentifier else { return nil }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,kAXRoleAttribute as CFString,&role) == .success,
              ["AXTextField","AXTextArea","AXComboBox"].contains(role as? String ?? "") else { return nil }
        var kind: CFTypeRef?
        AXUIElementCopyAttributeValue(element,kAXSubroleAttribute as CFString,&kind)
        guard kind as? String != "AXSecureTextField" else { return nil }
        return (pid,element)
    }
    @MainActor func captureRecipient() { recipient = focus() }
    @MainActor private func stillFocused(_ target: (pid_t,AXUIElement)) -> Bool {
        guard let now = focus() else { return false }
        return target.0 == now.0 && CFEqual(target.1,now.1)
    }
    @MainActor func inject(text: String) async -> InjectionOutcome {
        guard !text.isEmpty else { return .injected }
        let target = recipient
        recipient = nil
        let canPaste = target.map { stillFocused($0) } == true && !shouldSkipPaste()
        if canPaste, let target, tryAXInsertion(text: text, into: target.1) { return .injected }
        let pb = NSPasteboard.general
        let snapshot = canPaste ? ClipboardSnapshot.capture(pb) : nil
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        guard pb.writeObjects([item]) else { return .failed("Не удалось скопировать текст") }
        let change = pb.changeCount
        guard let target, let snapshot, stillFocused(target) else { return .copiedToClipboard }
        postCmdV(to: target.0)
        await Self.waitForPasteAcknowledgement(timeout: 0.25)
        if pb.changeCount == change { snapshot.restore(to: pb) }
        return .injected
    }

    /// Вернуть true если frontmost app — Finder и т.п., где Cmd+V не должен делать paste текста.
    @MainActor
    private func shouldSkipPaste() -> Bool {
        let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let skip: Set<String> = [
            "com.apple.finder",
            "com.apple.dock",
            "com.apple.SystemUIServer",
            "com.apple.controlcenter",
            "com.apple.Spotlight",
            "com.golos-app.golos",  // мы сами
        ]
        return skip.contains(bundleId)
    }

    // MARK: - AX insertion

    @MainActor
    private func tryAXInsertion(text: String, into axElement: AXUIElement) -> Bool {
        // Read-back verification. Qt/Electron-приложения (Telegram Desktop) отвечают
        // .success на set kAXSelectedText, но фактически НИЧЕГО не вставляют — текст
        // молча терялся, т.к. мы возвращали true и не доходили до Cmd+V fallback.
        // Поэтому считаем успехом только реальное изменение значения поля. Если
        // значение недоступно (AXGroup у Electron и т.п.) — тоже провал → Cmd+V.
        guard let before = axValue(axElement) else { return false }

        let err = AXUIElementSetAttributeValue(
            axElement,
            kAXSelectedTextAttribute as CFString,
            text as CFString
        )
        guard err == .success else { return false }

        return axValue(axElement) != before
    }

    /// Значение фокусного элемента (kAXValue) как строка, либо nil если недоступно.
    @MainActor
    private func axValue(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXValueAttribute as CFString, &value
        ) == .success else { return nil }
        return value as? String
    }

    // MARK: - Pasteboard polling

    /// Polls `pasteboard.changeCount` until it differs from `initialCount` or `timeout` elapses.
    /// Returns `true` if a change was detected.
    static func waitForPasteboardChange(
        pasteboard: NSPasteboard,
        initialCount: Int,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pasteboard.changeCount != initialCount { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)  // 5ms
        }
        return pasteboard.changeCount != initialCount
    }

    /// Minimum 30ms acknowledgement wait — gives the front app time to read the pasteboard
    /// before we restore it. Does not poll changeCount (we don't know what to watch for).
    static func waitForPasteAcknowledgement(timeout: TimeInterval) async {
        try? await Task.sleep(nanoseconds: 30_000_000)  // 30ms minimum
    }

    // MARK: - Helpers

    private func postCmdV(to pid: pid_t) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let vCode: CGKeyCode = 0x09 // 'v'
        let down = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: vCode, keyDown: false)
        up?.flags = .maskCommand
        down?.postToPid(pid)
        up?.postToPid(pid)
    }
}
