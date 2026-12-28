import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct LocalDoc: Identifiable, Codable {
  var id: URL { url }
  let url: URL
  var text: String {
    didSet { if text != oldValue { revision = UUID() } }
  }
  var status: String
  var revision: UUID? = UUID()
  mutating func preserveRevision(of previous: LocalDoc) {
    if url == previous.url, text == previous.text, let known = previous.revision { revision = known }
  }
  var modified: Date?
  var bytes: Int?
  var managed: Bool?
  /// A copy/sync tool can preserve the date and length when replacing a file.
  /// This local stat stamp is distinct from the revision of the extracted text.
  var fileStamp: WorkspaceFile.Revision?
  func matches(_ q: String) -> Bool {
    !q.isEmpty
      && (url.lastPathComponent.localizedCaseInsensitiveContains(q)
        || text.localizedCaseInsensitiveContains(q))
  }
  func excerpt(_ q: String) -> String {
    let start =
      text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive])?.lowerBound
      ?? text.startIndex
    let from = text.index(start, offsetBy: -48, limitedBy: text.startIndex) ?? text.startIndex
    return String(text[from...].prefix(280)).replacingOccurrences(of: "\n", with: " ")
  }
  static let formats = ["md", "markdown", "txt", "csv", "tsv", "json", "pdf"]
  static let allFormats = formats + ["docx", "png", "jpg", "jpeg", "heic", "tif", "tiff"]
  static func extract(_ input: URL, workspaceFile: URL? = nil) -> LocalDoc {
    // A folder enumerator can supply cached metadata from before an edit.
    var url = input
    url.removeAllCachedResourceValues()
    var d = LocalDoc(url: url, text: "", status: "Не удалось прочитать")
    guard url.isFileURL,
      let info = try? url.resourceValues(forKeys: [
        .fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey,
      ]), info.isRegularFile == true, info.isSymbolicLink != true
    else { return d }
    d.modified = info.contentModificationDate
    d.bytes = info.fileSize
    guard (info.fileSize ?? .max) <= 10_000_000 else {
      d.status = "Файл больше 10 МБ"
      return d
    }
    guard let data = try? WorkspaceStorage.documentData(at: url, excluding: workspaceFile, maximumBytes: 10_000_000)
    else { return d }
    if url.pathExtension.lowercased() == "pdf" {
      guard let pdf = PDFDocument(data: data), !pdf.isLocked else { return d }
      for i in 0..<min(pdf.pageCount, 300) {
        if let str = pdf.page(at: i)?.string { d.text += str + "\n" }
        if d.text.count > 300000 { break }
      }
      if pdf.pageCount > 300 { d.status = "Первые 300 страниц" }
    } else {
      guard formats.contains(url.pathExtension.lowercased()),
        let s = String(data: data, encoding: .utf8)
      else { return d }
      d.text = s
    }
    d.text = d.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if d.text.isEmpty {
      d.status = url.pathExtension.lowercased() == "pdf" ? "Нет текстового слоя" : "Пустой файл"
    } else if d.text.count > 300000 {
      d.text = String(d.text.prefix(300000))
      d.status = "Первые 300 тыс. знаков"
    } else if d.status != "Первые 300 страниц" {
      d.status = "В индексе"
    }
    return d
  }
  typealias FolderReader = @Sendable (URL) async throws -> String

  static func read(_ input: URL, reader: FolderReader?, workspaceFile: URL?) async -> LocalDoc? {
    // A file may be replaced while an earlier member of the batch is in OCR.
    let start = try? WorkspaceFile.revision(at: input)
    guard !WorkspaceStorage.isHistory(input, at: workspaceFile) else { return nil }
    guard let start else { return LocalDoc(url: input, text: "", status: "Не удалось прочитать") }
    var result = await readContents(input, reader: reader, workspaceFile: workspaceFile)
    guard !WorkspaceStorage.isHistory(input, at: workspaceFile) else { return nil }
    guard start == (try? WorkspaceFile.revision(at: input)) else {
      return LocalDoc(url: input, text: "", status: "Файл изменился · проверю ещё раз")
    }
    result.fileStamp = start
    return result
  }

  private static func readContents(_ input: URL, reader: FolderReader?, workspaceFile: URL?) async -> LocalDoc {
    guard let reader else { return extract(input, workspaceFile: workspaceFile) }
    var url = input
    url.removeAllCachedResourceValues()
    let flags: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
    var result = LocalDoc(url: url, text: "", status: "Не удалось прочитать")
    guard url.isFileURL, allFormats.contains(url.pathExtension.lowercased()),
          let start = try? url.resourceValues(forKeys: flags),
          start.isRegularFile == true, start.isSymbolicLink != true else { return result }
    result.modified = start.contentModificationDate
    result.bytes = start.fileSize
    guard (result.bytes ?? .max) <= 10_000_000 else {
      result.status = "Файл больше 10 МБ"
      return result
    }
    do {
      let value = try await reader(url).clean
      try Task.checkCancellation()
      url.removeAllCachedResourceValues()
      guard let end = try? url.resourceValues(forKeys: flags), end.isRegularFile == true, end.isSymbolicLink != true,
            start.contentModificationDate == end.contentModificationDate, start.fileSize == end.fileSize else {
        result.status = "Файл изменился · повторю при обновлении"
        result.modified = nil
        return result
      }
      result.text = String(value.prefix(300_000))
      result.status = value.isEmpty ? "Текст не найден" : result.text == value ? "В индексе" : "Первые 300 тыс. знаков"
    } catch {
      result.status = "Не удалось прочитать · обнови индекс"
    }
    return result
  }

  static func collect(_ urls: [URL], forIndex: Bool, extended: Bool = false,
                      workspaceFile: URL? = nil) -> ([URL], Bool) {
    var paths = [URL]()
    var truncated = false
    func append(_ u: URL) {
      guard u.isFileURL, !paths.contains(u), !WorkspaceStorage.isHistory(u, at: workspaceFile) else { return }
      if !forIndex || (extended ? allFormats : formats).contains(u.pathExtension.lowercased()) { paths.append(u) }
    }
    for u in urls where u.isFileURL {
      if (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
        if let files = FileManager.default.enumerator(
          at: u, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
          options: [.skipsHiddenFiles, .skipsPackageDescendants])
        {
          for case let f as URL in files {
            guard let r = try? f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              r.isRegularFile == true, r.isSymbolicLink != true
            else { continue }
            append(f)
            if paths.count > 50 { break }
          }
        }
      } else {
        append(u)
      }
      if paths.count > 50 {
        truncated = true
        break
      }
    }
    return (Array(paths.prefix(50)), truncated)
  }
}
extension Model {
  func exampleSources(_ query: String) -> [Detail] {
    guard demo else { return [] }
    return [Detail.meeting, .doc].filter {
      query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
        || Sample.content($0).localizedCaseInsensitiveContains(query)
    }
  }
  func choose(index: Bool, folder: Bool = false, images: Bool = false, revealSources: Bool = false) {
    let panel = NSOpenPanel()
    panel.title = index ? "Добавить в источники проекта" : "Прикрепить к сообщению"
    panel.canChooseFiles = !folder
    panel.canChooseDirectories = folder
    panel.allowsMultipleSelection = true
    if images {
      panel.allowedContentTypes = [.image]
    } else if !folder {
      let formats = knowledge != nil && (!index || !demo) ? LocalDoc.allFormats : LocalDoc.formats
      panel.allowedContentTypes = formats.compactMap { UTType(filenameExtension: $0) }
    }
    panel.prompt = index ? "Добавить" : "Прикрепить"
    if folder {
      panel.message = index
        ? "«Голос» проверяет папку каждые 10 секунд, пока приложение работает. До 50 файлов по 10 МБ. Поиск по папке работает только на этом Mac."
        : "Файлы из папки будут приложены только к этому сообщению. Новые файлы не добавятся автоматически."
    } else {
      panel.message = index
        ? (linked && knowledge != nil
           ? "В проекте сохранится отдельная копия документа для ссылок и памяти. Изменения исходного файла в неё не попадут."
           : "В проекте останется локальная копия. Исходный файл не изменится.")
        : "Файл будет доступен только в этом сообщении. Распознавание текста выполняется на этом Mac."
    }
    let project = uid
    let conversation = threads[current].token
    panel.begin { [weak self] result in
      guard result == .OK, let self else { return }
      guard self.uid == project, index || self.threads[self.current].token == conversation else {
        self.warning = "Чат или проект изменился. Выбери файлы ещё раз."
        return
      }
      if revealSources { self.revealProjectSources() }
      self.receive(panel.urls, index: index, importSnapshot: index && !folder)
    }
  }
  func receive(_ urls: [URL], index: Bool, importSnapshot: Bool = false) {
    guard !importing else {
      warning = "Дождись окончания импорта."
      return
    }
    let dirs =
      index
      ? urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
      : []
    let workspaceFile = host?.url
    let singles = urls.filter { !dirs.contains($0) && !WorkspaceStorage.isHistory($0, at: workspaceFile) }
    if singles.count + dirs.count != urls.count {
      warning = "Файл с историей чатов и задач «Голоса» пропущен. Выбери другой документ."
      if dirs.isEmpty && singles.isEmpty { return }
    }
    if !dirs.isEmpty {
      connect(dirs)
      if singles.isEmpty { return }
    }
    // Explicit file import can pin a version for memory. A drop or a refresh
    // of a watched file must never silently create a permanent second copy.
    let newFiles = index && linked && knowledge != nil
      ? singles.filter { input in importSnapshot || !docs.contains(where: { $0.url == input }) } : []
    let localFiles = singles.filter { !newFiles.contains($0) }
    importing = true
    let indexed = Set(docs.map(\.url))
    let folderReader = knowledge?.folderText
    let target = current
    let token = threads[target].token
    Task {
      if !newFiles.isEmpty, let knowledge { await knowledge.enqueue(uid, newFiles) }
      guard !localFiles.isEmpty else { importing = false; return }
      let (found, limited) = await Task.detached(priority: .userInitiated) {
        LocalDoc.collect(localFiles, forIndex: index, extended: folderReader != nil, workspaceFile: workspaceFile)
      }.value
      if found.isEmpty {
        warning =
          "Нет подходящих файлов. Для индексации выбери текстовый PDF, TXT, Markdown, CSV или JSON."
      }
      if limited { warning = "За один раз добавляются первые 50 файлов." }
      if index {
        let result = await Task.detached(priority: .utility) {
          var result = [LocalDoc]()
          for url in found {
            if let doc = await LocalDoc.read(url, reader: folderReader, workspaceFile: workspaceFile) {
              result.append(doc)
            }
          }
          return result
        }.value
        if result.count < found.count {
          warning = "Файл с историей чатов и задач «Голоса» пропущен. Выбери другой документ."
        }
        for var d in result {
          if let i = docs.firstIndex(where: { $0.url == d.url }) {
            d.preserveRevision(of: docs[i])
            d.managed = docs[i].managed
            docs[i] = d
          } else {
            // The folder may have been disconnected while extraction was running.
            guard !indexed.contains(d.url) else { continue }
            docs.append(d)
          }
          if preview?.url == d.url { preview = d }
        }
      } else {
        guard threads.indices.contains(target), threads[target].token == token else {
          importing = false
          return
        }
        let supported = found.filter { LocalDoc.allFormats.contains($0.pathExtension.lowercased()) }
        if supported.count != found.count {
          warning = "Некоторые файлы пропущены. Можно прикрепить PDF, DOCX, текст, таблицу CSV или изображение."
        }
        for u in supported where !threads[target].attachments.contains(where: { $0.url == u }) {
          threads[target].attachments.append(Attachment(u))
        }
        focusPrompt += 1
      }
      importing = false
      if !dirs.isEmpty { await refresh() }
    }
  }
}
struct SourcesPage: View {
  @State private var checking = false
  @Environment(Model.self) var m
  @State var query = ""
  @State var target = false
  var body: some View {
    VStack(alignment: .leading, spacing: 17) {
      GlyphLabel(m.name, systemImage: "folder").foregroundStyle(UI.muted)
      Text("Источники").font(.system(size: 23, weight: .semibold))
      MaterialScope(meetings: false)
      Text(
        "Файлы сохраняются в индексе проекта на этом Mac. Подключённые папки обновляются каждые 10 секунд, пока работает «Голос»."
      ).lineSpacing(4).foregroundStyle(UI.muted)
      HStack(spacing: 9) {
        Button {
          m.choose(index: true)
        } label: {
          Label("Добавить файлы", systemImage: "doc.badge.plus")
        }
        Button {
          m.choose(index: true, folder: true)
        } label: {
          Label("Добавить папку", systemImage: "folder.badge.plus")
        }
      }.buttonStyle(Pill()).disabled(m.importing)
      Text(m.knowledge?.folderText != nil
           ? "PDF, DOCX, изображения, TXT, Markdown, CSV, TSV и JSON. В папке — до 50 файлов по 10 МБ."
           : "PDF с текстом, TXT, Markdown, CSV и JSON до 10 МБ. До 50 файлов за раз или на папку.")
        .font(
          .system(size: 12.5)
        ).foregroundStyle(UI.muted)
      FolderRows().task(id: m.scanning) {
        guard m.scanning else { checking = false; return }
        do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
        checking = m.scanning
      }
      if m.demo || !m.docs.isEmpty || !m.meetings.isEmpty || !query.isEmpty {
        HStack {
          Glyph("magnifyingglass")
          TextField("Поиск по названию и тексту источников", text: $query)
          if !query.isEmpty { Icon("xmark", "Сбросить поиск", 11) { query = "" } }
        }.entry()
      }
      if m.importing || checking {
        HStack {
          ProgressView().controlSize(.small)
          Text(m.importing ? "Индексирую документы…" : "Проверяю папки…")
        }
      }
      let examples = m.exampleSources(query)
      if m.demo {
        ForEach([Detail.meeting, .doc]) { d in
          if examples.contains(d) {
            Rule()
            Button {
              m.view(Sample.source(d, query))
            } label: {
              HStack(spacing: 10) {
                Glyph(d.icon, 18)
                VStack(alignment: .leading, spacing: 5) {
                  Text(d.title).fontWeight(.medium)
                  Text(d == .doc ? "Документ, версия 2" : "Встреча, 42 мин").foregroundStyle(
                    UI.muted
                  ).font(.system(size: 13))
                }
                Spacer()
                Glyph("chevron.right", 12)
              }.frame(minHeight: 38).padding(5).hover()
            }
          }
        }
      }
      let found = m.meetings.filter { $0.matches(query) }
      ForEach(found) { t in
        Button {
          m.view(Attachment(t))
        } label: {
          GlyphLabel("Встреча · " + t.name, systemImage: "waveform").padding(6).hover()
        }
      }
      let filtered = m.docs.filter { query.isEmpty || $0.matches(query) }
      if found.isEmpty && filtered.isEmpty && examples.isEmpty && !m.importing {
        Text(
          query.isEmpty
            ? "В этом проекте пока нет источников." : "Ничего не найдено."
        ).foregroundStyle(UI.muted)
      }
      ForEach(filtered) { d in
        Rule()
        HStack {
          Button {
            m.view(Attachment(d))
          } label: {
            VStack(alignment: .leading, spacing: 5) {
              Text(d.url.lastPathComponent).lineLimit(2).fontWeight(.medium)
              Text(d.url.pathExtension.uppercased() + "   " + d.status).foregroundStyle(UI.muted)
                .font(.system(size: 12.5))
            }
          }
          Spacer()
          Icon("paperclip", "Прикрепить к сообщению") { m.attach(Attachment(d)) }
          Icon("arrow.clockwise", "Обновить индекс") { m.receive([d.url], index: true) }
          Icon("minus.circle", "Исключить из индекса, оставив оригинал") {
            m.exclude(d.url)
          }
        }
        if !query.isEmpty { Text(d.excerpt(query)).lineLimit(3).foregroundStyle(UI.muted) }
      }
      Text("Перетащи сюда файлы или папку").font(.system(size: 13)).foregroundStyle(UI.muted).frame(
        maxWidth: .infinity
      ).padding(.vertical, 20).overlay(
        RoundedRectangle(cornerRadius: 12).stroke(
          target ? UI.blue : UI.muted.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
    }.frame(maxWidth: .infinity, minHeight: 360, alignment: .topLeading)
      .overlay { if target { RoundedRectangle(cornerRadius: 10).stroke(UI.blue) } }
      .dropDestination(for: URL.self) { items, _ in
        m.receive(items, index: true)
        return true
      } isTargeted: {
        target = $0
      }
  }
}
struct FilePage: View {
  let scroll: ScrollViewProxy
  @Environment(Model.self) var m
  var body: some View {
    if let d = m.preview {
      VStack(alignment: .leading, spacing: 15) {
        Button {
          m.open(.files)
        } label: {
          GlyphLabel(m.name + " › Источники", systemImage: "books.vertical")
        }
        Text(d.url.lastPathComponent).font(.system(size: 22, weight: .semibold))
        Text(d.status).foregroundStyle(UI.muted)
        HStack {
          Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([d.url]) }
          Button("Прикрепить к чату") { m.attach(Attachment(d)) }
        }.foregroundStyle(UI.blue)
        if m.docs.contains(where: { $0.id == d.id }) {
          HStack {
            Button("Обновить индекс") { m.receive([d.url], index: true) }
            Button("Исключить из индекса") {
              m.exclude(d.url)
              m.open(.files)
            }.help("Оригинал останется на диске")
          }.buttonStyle(Pill()).disabled(m.importing)
        }
        Rule()
        if let ref = m.previewLink, ref.fromIndex && !ref.refers(to: d) {
          Text("Файл обновился. Ниже показана текущая версия.").foregroundStyle(UI.muted)
          LocalPassageViewer(text: d.text, key: nil, scroll: scroll).id(d.revision)
        } else {
          LocalPassageViewer(text: d.text, key: m.previewLink?.segmentKey, scroll: scroll).id(d.revision)
        }
      }
    }
  }
}
