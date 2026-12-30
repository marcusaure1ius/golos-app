// Offline reviewer for synthetic images from WorkspaceKit and DictationKit.
// It never captures a window or changes the reference folder.
import Foundation
import CoreGraphics
import ImageIO
import CryptoKit

struct Scenario {
    let id: String, label: String, width: Int, height: Int
    let folder: String
    static func pill(_ id: String, _ label: String) -> Scenario {
        Scenario(id, label, 400, 96, folder: "pills")
    }

    init(_ id: String, _ label: String, _ width: Int = 1360, _ height: Int = 812, folder: String = "workspace") {
        self.folder = folder
        self.id = id
        self.label = label
        self.width = width
        self.height = height
    }
}

// Deliberately independent of the implementation's enumerated views. Losing
// a whole screen from test discovery must fail even on the very first run.
let scenes: [Scenario] = [
    .init("task", "Чат и задача"), .init("narrow", "Чат в узком окне", 960, 635),
    .init("blank", "Новый чат"), .init("search", "Поиск по проекту"),
    .init("tooltip", "Подсказка поиска"), .init("attachments", "Вложения"),
    .init("board", "Доска", 960, 635), .init("list", "Список и подзадачи"),
    .init("newTask", "Создание задачи", 960, 635), .init("deadline", "Календарь"),
    .init("project", "Создание проекта"), .init("transcript", "Добавление встречи"),
    .init("inbox", "Входящие"), .init("appearance", "Внешний вид", 960, 635),
    .init("agentConsent", "Агент · подтверждение отправки", 960, 635),
    .init("agentReview", "Агент · сверка и черновик"),
    .init("agentSaved", "Агент · сохранённая задача"),
    .init("agentStopped", "Агент · остановка", 960, 635),
    .init("agentBrief", "Контекст проекта"),
    .init("boardConnect", "Подключение Constance", 960, 635),
    .init("boardConflict", "Состояние доски Constance"),
    .init("boardDecision", "Сравнение двух версий", 672, 510),
    .init("boardConfirm", "Подтверждение отправки в Constance", 672, 510),
    .init("boardTasks", "Состояние сверки в задачах"),
    .init("suggestions", "Входящие · поручения без задач"),
    .init("notificationOptions", "Уведомления", 960, 635),
    .init("rules", "Автоматизации", 960, 635),
    .init("ruleHistory", "После встречи · журнал"),
    .init("ruleResult", "После встречи · результат"),
    .init("boardHeld", "Constance · проверка совпадения", 680, 835),
    .init("boardPending", "Constance · приостановка и очередь", 960, 635),
    .init("inboxCompact", "Входящие · два источника и открытая задача", 960, 635),
    .init("ruleCompact", "Проверка встречи · узкое окно", 960, 635),
    .init("ruleCompleted", "Проверка встречи · принятые решения"),
    .init("ruleMissing", "Проверка встречи · недоступный материал", 960, 635),
    .init("rulePaused", "Проверка встречи · на паузе", 960, 635),
    .init("ruleSource", "Проверка встречи · возврат из цитаты", 960, 635),
    .init("boardLocal", "Constance · исключение задачи и возврат"),
    .init("quick", "Быстрый вопрос", 366, 106), .init("conversation", "Развёрнутая панель", 366, 650),
    .pill("hold", "Диктовка при удержании"), .pill("toggle", "Непрерывная диктовка"),
    .pill("busy", "Распознавание"), .pill("microphone", "Ошибка микрофона"),
    .pill("model", "Подготовка модели")
]

struct CheckError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct Frame {
    let width: Int, height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = .init(repeating: 255, count: width * height * 4)
    }

    init(_ file: URL, _ scene: Scenario) throws {
        self.init(width: scene.width, height: scene.height)
        let properties = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink == false,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = size[kCGImagePropertyPixelWidth] as? Int,
              let h = size[kCGImagePropertyPixelHeight] as? Int,
              (w == width && h == height || w == 2 * width && h == 2 * height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw CheckError("Невозможно открыть PNG или изменились размеры")
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: Int(rect.width), height: Int(rect.height),
              bitsPerComponent: 8, bytesPerRow: Int(rect.width) * 4, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CheckError("Нет контекста рисования") }
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
        guard hasContent else { throw CheckError("Кадр пуст или почти одноцветный") }
    }

    var hasContent: Bool {
        var dark = 0, light = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let value = Int(pixels[i]) + Int(pixels[i+1]) + Int(pixels[i+2])
            if value < 3 * 118 { dark += 1 }
            if value > 3 * 143 { light += 1 }
        }
        return min(dark, light) > max(25, width * height / 1500)
    }

    func changes(from reference: Frame) -> Delta {
        precondition(reference.width == width && reference.height == height)
        let columns = (width + 31) / 32
        var counts = [Int](repeating: 0, count: columns * ((height + 31) / 32))
        var result = Delta()
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if (0..<3).allSatisfy({ abs(Int(pixels[i + $0]) - Int(reference.pixels[i + $0])) < 16 }) { continue }
            let x = (i / 4) % width, y = (i / 4) / width
            let tile = x / 32 + (y / 32) * columns
            counts[tile] += 1
            result.total += 1
            if counts[tile] > result.peak {
                result.peak = counts[tile]
                result.x = x / 32 * 32
                result.y = y / 32 * 32
            }
        }
        return result
    }
}

struct Delta {
    var total = 0, peak = 0, x = 0, y = 0
    var significant: Bool { peak >= 20 || total >= 96 }
}

// Negative controls: catch a displaced small control even on a mostly empty
// screen, but tolerate two levels of antialiasing noise on every pixel.
func verifyComparator() throws {
    func control(_ x: Int) -> Frame {
        var image = Frame(width: 640, height: 480)
        for row in 60..<76 {
            for col in x..<(x+16) {
                let offset = (row * image.width + col) * 4
                for channel in 0..<3 { image.pixels[offset + channel] = 20 }
            }
        }
        return image
    }
    let a = control(160), b = control(162)
    var noisy = a
    noisy.pixels = a.pixels.map { $0 - 2 }
    guard !Frame(width: 640, height: 480).hasContent, a.hasContent, !a.changes(from: a).significant,
          !noisy.changes(from: a).significant, b.changes(from: a).significant else {
        throw CheckError("Контрольный сдвиг или отсев пустого кадра не сработал")
    }
}

/// The compact fixture places a six-line draft above the submit controls.
/// Both final lines have ascenders and descenders. Comparing visible ink
/// catches clipping even when only a few pixels change in the whole window.
/// Frame normalises both 1x and 2x input to the same logical coordinates.
func verifyComposer(_ folder: URL) throws {
    let scene = Scenario("draft", "Длинный черновик", 960, 635, folder: "compact")
    for name in ["light", "dark", "notice-light", "notice-dark"] {
        let dark = name.hasSuffix("dark")
        let frame = try Frame(folder.appendingPathComponent(name + ".png"), scene)
        var heights: [Int] = []
        var run = 0
        // Left edge of the six sentences, excluding chips and the controls.
        for y in 440..<584 {
            var count = 0
            for x in 30..<137 {
                let value = frame.pixels[4 * (frame.width * y + x) + 1]
                if dark ? value > 166 : value < 126 { count += 1 }
            }
            if count >= 2 {
                run += 1
            } else if run > 0 {
                heights.append(run)
                run = 0
            }
        }
        if run > 0 { heights.append(run) }
        guard heights.count == 6, heights.allSatisfy({ $0 >= 9 }),
              heights[5] >= 11, heights[5] >= heights[4] - 2 else {
            throw CheckError("Черновик \(name).png — проверь шесть строк и нижний край текста. Высота строк \(heights)")
        }
    }
    print("UI_COMPOSER checked=4 visibleLines=6")
}

// Both 420pt fixtures show the same partially processed job, first awaiting
// consent, then paused inside the approved request. The toolbar and the
// spinner also change, so comparing whole images would miss a stale prompt.
// Use the enabled cancel caption in the first frame as a contrast reference.
func verifySending(_ frame: Frame, pending: Frame, dark: Bool) throws {
    func ink(_ image: Frame, rows: Range<Int>) -> Int {
        var count = 0
        for y in rows {
            for x in 38..<382 {
                let green = image.pixels[4 * (y * image.width + x) + 1]
                if dark ? green > 166 : green < 126 { count += 1 }
            }
        }
        return count
    }
    // The status line sits between the meeting title and the chunk counter.
    // Ignore the spinner area. A disabled toolbar must not count as progress.
    var changed = 0
    for y in 188..<214 {
        for x in 60..<382 {
            let i = 4 * (y * frame.width + x) + 1
            if abs(Int(frame.pixels[i]) - Int(pending.pixels[i])) >= 32 { changed += 1 }
        }
    }
    guard changed >= 96 else { throw CheckError("При отправке остался запрос согласия") }
    // Without the request text or review action, cancel moves directly
    // below the counter. No second row of actions should remain below it.
    let enabled = ink(pending, rows: 314..<353)
    let cancel = ink(frame, rows: 237..<280)
    guard enabled > 100, cancel * 4 >= enabled * 3, cancel * 4 <= enabled * 5,
          ink(frame, rows: 285..<440) < 20 else {
        throw CheckError("Во время отправки нужна одна видимая активная отмена")
    }
}

// A host run produces these in addition to the package gallery. Keep this
// list independent of the capture code. Check paired states within one run:
// the dates in real memory entries make a moving cross-day baseline unsafe.
func verifyMemory(_ root: URL) throws {
    struct Record: Decodable {
        let file: String
        let sha256: String
        let fake_calls: Int
    }
    let main = ["loading": 1200, "overview": 1200, "queue": 1200, "provenance": 1200,
                "checked-source": 1200, "history": 1200, "manual-unchanged": 820,
                "manual-editor": 820, "manual-return": 820, "manual-preview": 1400,
                "manual-receipt": 900, "manual-date-preview": 920, "manual-replaced": 980,
                "manual-retract": 920, "cancelled": 1200, "exact-context": 2400,
                "owner-denied": 1200, "empty": 1200]
    let jobs = ["partial-consent", "working", "network-error", "insufficient",
                "cancelled-job", "waiting-index", "limited"]
    var names = Set<String>()
    for (manifest, width, sizes) in [
        ("render-manifest.json", 540, main),
        ("queue-render-manifest.json", 420, Dictionary(uniqueKeysWithValues: jobs.map { ($0, 1200) }))
    ] {
        let entries = try JSONDecoder().decode([Record].self, from: Data(contentsOf: root.appendingPathComponent(manifest)))
        guard entries.count == sizes.count * 2 else { throw CheckError("Неполный список снимков в \(manifest)") }
        for (id, height) in sizes.sorted(by: { $0.key < $1.key }) {
            let scene = Scenario(id, id, width, height)
            var light: Frame?
            for theme in ["light", "dark"] {
                let name = "\(id)-\(theme).png"
                let file = root.appendingPathComponent(name)
                guard names.insert(name).inserted, let record = entries.first(where: { $0.file == name }),
                      (width == 540 ? record.fake_calls == 1 : (1...5).contains(record.fake_calls)) else {
                    throw CheckError("Отсутствует \(name) или изменилось число обращений к тестовой модели")
                }
                let frame = try Frame(file, scene)
                let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
                guard record.sha256 == digest else { throw CheckError("Изменился снимок \(name)") }
                if let light {
                    guard frame.changes(from: light).significant else { throw CheckError("Темы совпали в \(name)") }
                } else { light = frame }
                if id == "working" {
                    let pending = try Frame(root.appendingPathComponent("partial-consent-\(theme).png"), scene)
                    try verifySending(frame, pending: pending, dark: theme == "dark")
                }
                if id == "manual-return" || id == "manual-unchanged" {
                    let editor = try Frame(root.appendingPathComponent("manual-editor-\(theme).png"), scene)
                    let changed = frame.changes(from: editor).significant
                    if id == "manual-return" && changed { throw CheckError("Возврат изменил видимый черновик в \(name)") }
                    if id == "manual-unchanged" && !changed { throw CheckError("Не различаются исходный текст и правка в \(name)") }
                }
            }
        }
    }
    let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".png") }
    guard Set(files) == names else { throw CheckError("Набор снимков памяти не совпадает с заявленным") }
    print("UI_MEMORY checked=\(names.count) themes=2 editorRestored=true")
}

func review(_ folder: URL, reference: URL?) throws {
    let manager = FileManager.default
    let compact = folder.appendingPathComponent("compact", isDirectory: true)
    if manager.fileExists(atPath: compact.path) { try verifyComposer(compact) }
    if let reference {
        let old = reference.resolvingSymlinksInPath().standardizedFileURL.path
        let new = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard old != new, !new.hasPrefix(old + "/"), !old.hasPrefix(new + "/") else {
            throw CheckError("Эталон и новый прогон должны лежать в разных каталогах")
        }
        let before = folder.appendingPathComponent("before", isDirectory: true)
        try manager.createDirectory(at: before, withIntermediateDirectories: true)
        guard before.resolvingSymlinksInPath().standardizedFileURL.path == new + "/before" else {
            throw CheckError("Для отчёта нужен отдельный каталог before без символьных ссылок")
        }
    }
    var items = [String](), failed = 0, passed = 0
    // The approved 1.1.0 reference predates these routes. Still require
    // both current frames, dimensions and theme contrast for every route.
    let previous = reference.flatMap { try? String(contentsOf: $0.appendingPathComponent("revision.txt"), encoding: .utf8) }
    let legacy = previous?.trimmingCharacters(in: .whitespacesAndNewlines) == "d120359870bc8e548df64877c11dc178c5c6f1ad"
    let added = ["agentBrief","boardConnect","boardConflict","boardDecision","boardConfirm","boardTasks","suggestions","notificationOptions","rules","ruleHistory","ruleResult"]
    for scene in scenes {
        var light: Frame?
        for dark in [false, true] {
            let filename = scene.id + (dark ? "-dark.png" : "-light.png")
            let relative = "\(scene.folder)/" + filename
            let file = folder.appendingPathComponent(relative)
            let label = scene.label + (dark ? " · тёмная" : " · светлая")
            var status = "Снимок для проверки", flag = false, baseline = "", marker = ""
            do {
                let picture = try Frame(file, scene)
                if let light {
                    guard picture.changes(from: light).significant else { throw CheckError("Темы совпали") }
                } else { light = picture }
                if scene.id == "tooltip" || scene.id == "attachments" {
                    let plain = try Frame(folder.appendingPathComponent("workspace/task-" + (dark ? "dark" : "light") + ".png"), scene)
                    guard picture.changes(from: plain).significant else { throw CheckError("Нет отличий от окна без всплывающего элемента") }
                }
                if scene.id == "boardConfirm" {
                    let decision = try Frame(folder.appendingPathComponent("workspace/boardDecision-" + (dark ? "dark" : "light") + ".png"), scene)
                    guard picture.changes(from: decision).significant else { throw CheckError("Нет отдельного шага подтверждения отправки") }
                }
                if legacy && added.contains(scene.id) {
                    status = "Новый экран с версии 1.1.0 · проверить вручную"
                } else if let reference {
                    let oldFile = reference.appendingPathComponent(relative)
                    let prior = try Frame(oldFile, scene)
                    let delta = picture.changes(from: prior)
                    flag = delta.significant
                    status = flag ? "Изменено точек — \(delta.total)" : "В пределах допуска"
                    if flag {
                        try Data(contentsOf: oldFile).write(to: folder.appendingPathComponent("before/" + filename), options: .atomic)
                        baseline = "<a href=\"before/\(filename)\">Эталон</a>"
                        let x = 100 * Double(delta.x) / Double(scene.width)
                        let y = 100 * Double(delta.y) / Double(scene.height)
                        marker = "<i style=\"left:\(x)%;top:\(y)%;width:\(3200.0 / Double(scene.width))%;height:\(3200.0 / Double(scene.height))%\"></i>"
                    }
                }
                if !flag { passed += 1 }
            } catch {
                flag = true
                status = (error as? CheckError)?.description ?? "Не удалось прочитать кадр или его эталон"
            }
            if flag { failed += 1; print("UI ⚠ \(filename) — \(status)") }
            items.append("""
            <article class="\(flag ? "changed" : "ok")">
              <header><h2>\(label)</h2>\(baseline)</header>
              <a class="screen" href="\(relative)"><img loading="lazy" src="\(relative)" alt="\(label)">\(marker)</a>
              <footer>\(scene.width) × \(scene.height) · \(status)</footer>
            </article>
            """)
        }
    }
    let summary = reference == nil
      ? "Эталон не задан. Проверены наличие, размеры, содержимое кадров и различие тем."
      : "Сравнение с выбранным эталоном. Рамка показывает наиболее изменившийся участок."
    func revision(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let hash = value.hasSuffix("+") ? String(value.dropLast()) : value
        guard (7...64).contains(hash.count), hash.allSatisfy(\.isHexDigit) else { return nil }
        return value
    }
    func display(_ value: String?) -> String {
        guard let value else { return "версия неизвестна" }
        return "<span title=\"\(value)\">\(value.prefix(12))\(value.hasSuffix("+") ? " с локальными правками" : "")</span>"
    }
    let current = revision(ProcessInfo.processInfo.environment["GOLOS_REVIEW_REVISION"])
    let versionURL = folder.appendingPathComponent("revision.txt")
    if let current {
        try (current + "\n").write(to: versionURL, atomically: true, encoding: .utf8)
    }
    var header = "Голос &nbsp; / &nbsp; " + display(current)
    if let reference {
        let file = reference.appendingPathComponent("revision.txt")
        let metadata = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        var old: String?
        if metadata?.isSymbolicLink == false, metadata?.isRegularFile == true, (metadata?.fileSize ?? 1024) <= 100 {
            old = revision(try? String(contentsOf: file, encoding: .utf8))
        }
        header += " &nbsp; · &nbsp; Эталон — " + display(old)
    }
    let html = """
    <!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Голос · проверка интерфейса</title>
    <style>
    *{box-sizing:border-box}body{margin:0 auto;max-width:1840px;padding:42px 4vw;background:#f7f7f7;color:#191b1e;font:15px/1.45 -apple-system,BlinkMacSystemFont,sans-serif}
    h1{font-size:clamp(28px,3.4vw,46px);font-weight:600;letter-spacing:-.035em;line-height:1.1;margin:12px 0 18px}
    p{max-width:850px;color:#555b64;margin:6px 0}a{color:#005dd7}header{display:flex;align-items:center;justify-content:space-between;gap:10px;margin:0 0 14px}
    main{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(480px,100%),1fr));gap:22px;margin-top:24px}
    article{background:white;padding:18px;border:1px solid #dedfe0;border-radius:18px}h2{font-size:16px;margin:0;font-weight:550}
    footer{font-size:13px;color:#53585d;margin-top:12px}.screen{display:block;position:relative;max-width:100%;margin:auto;width:fit-content;overflow:hidden;border:1px solid #eee;border-radius:8px}
    img{display:block;max-width:100%;height:auto}i{position:absolute;outline:3px solid #ff5b29;outline-offset:2px;pointer-events:none}
    .changed{border-color:#ef864a}.changed footer{color:#a03a00;font-weight:500}label{display:inline-block;margin-top:20px}
    body:has(#filter:checked) .ok{display:none}input{accent-color:#202224}small{color:#636970;font-variant-numeric:tabular-nums}
    </style><small>\(header)</small>
    <h1>Проверка интерфейса</h1>
    <p>Проверено кадров — \(passed + failed). Требуют внимания — \(failed).</p><p>\(summary)</p>
    <p>Открой кадр, чтобы проверить читаемость и отступы в полном размере. Снимки сделаны без рамки окна macOS. Наведение и жесты проверяются в запущенном приложении.</p>
    \(failed == 0 ? "" : "<label><input id='filter' type='checkbox' checked> Только кадры с замечаниями</label>")
    <main>\(items.joined(separator:"\n"))</main></html>
    """
    try html.write(to: folder.appendingPathComponent("review.html"), atomically: true, encoding: .utf8)
    print("UI_REVIEW checked=\(passed+failed) flagged=\(failed) compared=\(reference != nil)")
    guard failed == 0 else { throw CheckError("Проверь отмеченные кадры в review.html") }
}

do {
    try verifyComparator()
    let args = CommandLine.arguments
    guard args.count == 2 || args.count == 3 else { throw CheckError("Укажи каталог прогона и при необходимости каталог эталонов.") }
    if args.count == 3, args[1] == "--memory" {
        try verifyMemory(URL(fileURLWithPath: args[2]))
    } else {
        try review(URL(fileURLWithPath: args[1]), reference: args.count == 3 ? URL(fileURLWithPath: args[2]) : nil)
    }
} catch {
    print("UI_REVIEW error — \(error)")
    exit(1)
}
