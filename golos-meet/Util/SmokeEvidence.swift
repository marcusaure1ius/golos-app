#if DEBUG
import AppKit
import WorkspaceKit
import ScreenCaptureKit

/// Explicit QA key only. Never record other processes or the normal workspace.
@MainActor enum SmokeEvidence {
    static func install() {
        guard UnifiedRuntime.smoke, Bundle.main.bundleIdentifier == "local.golos.combined.qa",
              let folder = ProcessInfo.processInfo.environment["GOLOS_SMOKE_IMAGES"] else { return }
        let destination = URL(fileURLWithPath:folder)
        // Exercise the actual status button action without starting audio services.
        let status = MenuBarController(onToggleRecording: {}, onOpenWindow: { WorkspaceAction.show() },
                                       onQuit: { NSApp.terminate(nil) }, onQuestion: { WorkspaceAction.quick.send() })
        status.install()
        // No titles, file paths or messages. Distinguish an actual close from
        // an accessibility client re-activating the dock icon to inspect it.
        _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                    object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                guard let window = notification.object as? NSWindow,
                      window.identifier?.rawValue.contains("workspace") == true else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    let live = NSApp.windows.filter { $0.identifier?.rawValue.contains("workspace") == true && $0.isVisible }
                    print("QA after window close: visible=\(live.count), status=\(status.statusItem != nil)")
                }
            }
        }
        // Optional development evidence of transient UI while a pointer is held down.
        if ProcessInfo.processInfo.environment["GOLOS_CAPTURE_DRAG"] == "1" {
            var last = 0.0, index = 0
            NSEvent.addLocalMonitorForEvents(matching: .leftMouseDragged) { event in
                if event.timestamp - last > 0.09, index < 25, let view = event.window?.contentView {
                    index += 1
                    last = event.timestamp
                    let frame = "Drag-" + String(index)
                    Task { @MainActor in await snap(view, destination, frame) }
                }
                return event
            }
        }
        var count = 0
        NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            if event.keyCode == 26, event.modifierFlags.contains([.command,.shift]), let window = event.window,
               window.identifier?.rawValue.contains("workspace") == true {
                window.setContentSize(window.frame.width > 1100 ? NSSize(width: 960, height: 635) : NSSize(width: 1460, height: 890))
                return nil
            }
            if event.keyCode == 28 && event.modifierFlags.contains([.command,.shift]) {
                status.statusItem?.button?.performClick(nil)
                return nil
            }
            guard [25,29].contains(event.keyCode), event.modifierFlags.contains([.command,.shift]),
                  let view = (event.window ?? NSApp.keyWindow)?.contentView else { return event }
            count += 1
            let frame = "Window-" + String(count)
            Task { @MainActor in await snap(view,destination,frame) }
            return nil
        }
        DispatchQueue.global().async {
            _ = readLine()
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
    static func snap(_ v: NSView, _ base: URL, _ name: String) async {
      do {
        guard let own = v.window,
          let window = try await SCShareableContent.currentProcess.windows.first(where: {
            Int($0.windowID) == own.windowNumber
          })
        else {
          print("Missing window")
          return
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let conf = SCStreamConfiguration()
        conf.width = Int(own.frame.width * 2)
        conf.height = Int(own.frame.height * 2)
        conf.showsCursor = false
        conf.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(
          contentFilter: filter, configuration: conf)
        let bmp = NSBitmapImageRep(cgImage: image)
        if let bytes = bmp.representation(using: .png, properties: [:]) {
          try bytes.write(to: base.appendingPathComponent(name + ".png"))
        }
      } catch { print(error.localizedDescription) }
    }
  }
#endif
