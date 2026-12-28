#if GALLERY || UITEST
  import ScreenCaptureKit
  import SwiftUI
  import AppKit
  @MainActor enum Gallery {
    static let sampleMarkdown =
      "## Проверка расчёта\n\n**Контрольная выборка** и `score`\n\n1. Проверить данные\n  - Выбрать операции\n  - Сравнить *оценки*\n\n| Модель | Точность |\n|---|---|\n| Пилот | 92% |\n\n> Пример на тестовых данных\n\n```swift\nlet score = 92\n```\n\n---\n\n[Документация](https://developer.apple.com/)"
    #if GALLERY
      static func go(_ m: Model, _ w: NSWindow, _ library: Library, _ layers: Layers) {
        Task {
          let base = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["STUDIO_RENDER"]
              ?? NSTemporaryDirectory(), isDirectory: true)
          @MainActor func shot(_ name: String, _ win: NSWindow? = nil) async {
            try? await Task.sleep(for: .milliseconds(780))
            if let v = (win ?? w).contentView {
              await snap(v, base, name)
              print(name, (win ?? w).frame.size)
            }
          }
          w.setContentSize(NSSize(width: 1460, height: 890))
          w.center()
          m.appearance = "Светлая"
          await shot("Project")
          NotificationCenter.default.post(
            name: .init("TestPopup"), object: "Прикрепить к сообщению")
          await shot("AttachMenu")
          layers.dismiss()
          NotificationCenter.default.post(name: .init("TestPopup"), object: "Открыть или создать")
          await shot("PanelMenu")
          layers.dismiss()
          try? await Task.sleep(for: .milliseconds(200))
          NotificationCenter.default.post(name: .init("TestHover"), object: "Поиск   ⌘K")
          await shot("Tooltip")
          layers.hideTip()
          NotificationCenter.default.post(name: .init("TestPopup"), object: "Меню чата")
          await shot("Menu")
          layers.dismiss()
          m.inbox = true
          await shot("Inbox")
          m.inbox = false
          m.open(.files)
          await shot("Sources")
          m.docs = [
            LocalDoc(
              url: URL(fileURLWithPath: "/synthetic/Example.txt"), text: "Контрольный пример",
              status: "В индексе"),
            LocalDoc(
              url: URL(fileURLWithPath: "/synthetic/scan.pdf"), text: "",
              status: "Нет текстового слоя"),
          ]
          m.importing = true
          await shot("Import")
          m.docs = []
          m.importing = false
          m.open(.task)
          m.attach(Attachment(.doc))
          m.threads[0].draft = "Как в схеме сейчас рассчитывают признаки?"
          m.send()
          try? await Task.sleep(for: .milliseconds(1990))
          await shot("Attachment")
          m.threads[0].messages = []
          m.show(1)
          m.show(0)
          m.newChat()
          m.threads[m.current].messages = [
            .init(
              question: "Покажи пример расчёта",
              answer:
                sampleMarkdown
            )
          ]
          await shot("Markdown")
          m.show(0)
          library.quick?.toggle()
          if let panel = library.quick?.window {
            await shot("Quick", panel)
            library.quick?.resize(false)
            await shot("QuickChat", panel)
          }
          library.quick?.close()
          m.open(.meeting)
          await shot("Meeting")
          m.open(.doc)
          await shot("Document")
          m.right = false
          await shot("Chat")
          m.open(.task)
          m.search = true
          await shot("Search")
          m.search = false
          m.settings = true
          await shot("Settings")
          m.preference = .connections
          await shot("Connections")
          m.preference = .agent
          await shot("Assistant")
          NotificationCenter.default.post(name: .init("TestPopup"), object: "Область поиска")
          await shot("Dropdown")
          layers.dismiss()
          m.settings = false
          m.open(.tasks)
          await shot("List")
          m.open(.task)
          await shot("FirstTab")
          m.open(.tasks)
          m.expanded = true
          m.board = true
          await shot("Board")
          m.expanded = false
          m.open(.task)
          w.setContentSize(NSSize(width: 1090, height: 640))
          await shot("Compact")
          w.setContentSize(NSSize(width: 940, height: 620))
          m.appearance = "Тёмная"
          await shot("Dark")
          m.appearance = "Светлая"
          w.setContentSize(NSSize(width: 1350, height: 820))
          library.create("Пилот", "Проверка гипотез")
          await shot("Empty")
          let p = library.m
          p.newTask()
          p.draftTask = "Подготовить выборку"
          p.create()
          p.draftPart = "Сверить формат"
          p.addPart()
          await shot("NewTask")
          library.move(0)
          await shot("Return")
          layers.dismiss()
          guard library.m === m, m.work.count == 4, p.work.count == 1, p.work[0].parts.count == 1
          else { fatalError("Project isolation failed") }
          NSApp.terminate(nil)
        }
      }
    #endif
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
