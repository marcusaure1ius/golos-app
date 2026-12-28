#if GALLERY || UITEST
  import AppKit

  @MainActor enum TestSession {
    #if UITEST
      static let runID =
        UUID(uuidString: ProcessInfo.processInfo.environment["FOCUS_ROUNDTRIP"] ?? "") ?? UUID()
      static func trace(_ message: String) {
        guard let path = ProcessInfo.processInfo.environment["FOCUS_EVIDENCE"] else { return }
        let url = URL(fileURLWithPath: path).appending(path: "events.log")
        let entry = String(format: "%.3f ", ProcessInfo.processInfo.systemUptime) + message + "\n"
        if let file = try? FileHandle(forWritingTo: url) {
          defer { try? file.close() }
          _ = try? file.seekToEnd()
          try? file.write(contentsOf: Data(entry.utf8))
        } else {
          try? Data(entry.utf8).write(to: url)
        }
      }
    #endif
    static func start(_ window: NSWindow) {
      window.isRestorable = false
      NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { _ in
        DispatchQueue.main.async { NSApp.terminate(nil) }
      }
      #if UITEST
        if let path = ProcessInfo.processInfo.environment["FOCUS_EVIDENCE"] {
          var index = 0
          var armed = false
          var probe = false
          var series = 0
          NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) {
            [weak window] event in
            guard let window, event.window === window || event.window is QuestionPanel else {
              return event
            }
            if event.type == .keyDown && event.keyCode == 28
              && event.modifierFlags.contains([.command, .shift])
            {
              armed = true
              trace("armed")
              return nil
            }
            if event.type == .keyDown && event.keyCode == 26
              && event.modifierFlags.contains([.command, .shift])
            {
              probe.toggle()
              trace("test pointer mode " + String(probe))
              if !probe {
                NotificationCenter.default.post(
                  name: .init("ProbePointer"), object: CGPoint(x: -200, y: -200))
              }
              return nil
            }
            if probe && event.type == .leftMouseDown, event.window === window,
              let view = window.contentView
            {
              let p = event.locationInWindow
              let loc = CGPoint(x: p.x, y: view.bounds.height - p.y)
              trace("test point " + String(describing: loc))
              NotificationCenter.default.post(name: .init("ProbePointer"), object: loc)
              return nil
            }
            if armed, let view = event.window?.contentView {
              armed = false
              series += 1
              let number = series
              let start = ProcessInfo.processInfo.systemUptime
              trace("series \(number)")
              for delay in [0, 40, 85, 125, 210, 480, 950] {
                Task { @MainActor in
                  try? await Task.sleep(for: .milliseconds(delay))
                  let name = String(format: "Series-%02d-%03d", number, delay)
                  trace(name + " request")
                  await Gallery.snap(view, URL(fileURLWithPath: path), name)
                  trace(
                    name + " captured "
                      + String(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)))
                }
              }
            }
            guard event.type == .keyDown, event.keyCode == 25,
              event.modifierFlags.contains([.command, .shift]),
              let v = event.window?.contentView,
              event.window === window || event.window is QuestionPanel
            else { return event }
            index += 1
            let file = String(format: "Step-%02d", index)
            Task { @MainActor in await Gallery.snap(v, URL(fileURLWithPath: path), file) }
            return nil
          }
        }
        // The test runner owns stdin. End this instance when the runner disconnects.
        DispatchQueue.global().async {
          _ = readLine()
          DispatchQueue.main.async { NSApp.terminate(nil) }
        }
      #endif
    }
  }
#endif
