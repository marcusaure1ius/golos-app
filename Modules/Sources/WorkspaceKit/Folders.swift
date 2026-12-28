import SwiftUI

enum FolderProblem: String, Codable, Hashable {
  case unavailable, interrupted, limit
  var title: String {
    switch self {
    case .unavailable: "Нет доступа к папке"
    case .interrupted: "Не удалось обновить папку"
    case .limit: "Папка добавлена не полностью"
    }
  }
  var detail: String {
    switch self {
    case .unavailable: "Проверь путь и доступ к папке."
    case .interrupted: "Попробуй обновить папку ещё раз."
    case .limit: "Для поиска доступны первые 50 файлов."
    }
  }
}

struct LinkFolder: Codable, Identifiable, Equatable {
  var url: URL
  var id: URL { url }
  var paused = false
  var status = "Проверяю…"
  var problem: FolderProblem?
  var excluded: [URL] = []
  var paths: [URL] = []
  var summary: String {
    if paused { return "Автообновление на паузе" }
    if problem != nil || status == "Проверяю…" { return status }
    let count = paths.count
    let unit = switch (count % 100, count % 10) {
    case (11...14, _): "файлов"
    case (_, 1): "файл"
    case (_, 2...4): "файла"
    default: "файлов"
    }
    return "\(count) \(unit) · Проверяю каждые 10 секунд"
  }
}
struct FolderScan {
  var link: LinkFolder
  var changed: [LocalDoc] = []
  init(_ folder: LinkFolder, _ previous: [LocalDoc], reader: LocalDoc.FolderReader?, force: Bool,
       workspaceFile: URL? = nil) async {
    let scan = Self.discover(folder, extended: reader != nil, workspaceFile: workspaceFile)
    link = scan.folder
    guard scan.ready else { return }
    for u in link.paths {
      if Task.isCancelled { return }
      let old = previous.first(where: { $0.url == u })
      let start = try? WorkspaceFile.revision(at: u)
      if !force, let start, old?.fileStamp == start { continue }
      guard var d = await LocalDoc.read(u, reader: reader, workspaceFile: workspaceFile) else {
        link.paths.removeAll { $0 == u }
        continue
      }
      d.managed = old.map { $0.managed == true } ?? true
      changed.append(d)
    }
    if link.problem == nil { link.status = "Авто · файлов \(link.paths.count)" }
  }

  private static func discover(_ folder: LinkFolder, extended: Bool, workspaceFile: URL?) -> (folder: LinkFolder, ready: Bool) {
    var link = folder
    let root = URL(fileURLWithPath: folder.url.path, isDirectory: true)
    var incomplete = false
    let fm = FileManager.default
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey,
    ]
    guard
      (try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map({
        $0.isDirectory == true && $0.isSymbolicLink != true
      }) == true,
      let files = fm.enumerator(
        at: root, includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles, .skipsPackageDescendants],
        errorHandler: { _, _ in
          incomplete = true
          return false
        })
    else {
      link.problem = .unavailable
      link.status = "Нет доступа · сохранена копия"
      return (link, false)
    }
    let formats = extended ? LocalDoc.allFormats : LocalDoc.formats
    let excluded = Set(folder.excluded.map { $0.standardizedFileURL.path })
    // A user may select an ancestor of Workspace.json. Indexing that file
    // would recursively copy other projects and trigger a new save each pass.
    func allowed(_ url: URL) -> Bool {
      !excluded.contains(url.standardizedFileURL.path) && !WorkspaceStorage.isHistory(url, at: workspaceFile)
    }
    var paths = [URL]()
    for case let entry as URL in files {
      if Task.isCancelled { return (link, false) }
      // Preserve the selected root spelling, including /var vs /private/var.
      let relative = entry.pathComponents.suffix(files.level).joined(separator: "/")
      let u = root.appending(path: relative, directoryHint: .notDirectory)
      guard let info = try? u.resourceValues(forKeys: keys) else {
        incomplete = true
        continue
      }
      guard info.isRegularFile == true, info.isSymbolicLink != true,
        formats.contains(u.pathExtension.lowercased()),
        allowed(u)
      else { continue }
      paths.append(u)
      if paths.count > 50 { break }
    }
    if incomplete {
      link.problem = .interrupted
      link.status = "Ошибка чтения · сохранена копия"
      return (link, false)
    }
    let cap = paths.count > 50
    if cap {
      // Keep the original subset stable. Never grow the folder beyond its cap
      // if the enumerator changes order or additional files arrive.
      let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
      let retained = folder.paths.filter { original in
        var path = original
        path.removeAllCachedResourceValues()
        guard allowed(path),
              path.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"),
              path.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPath),
              formats.contains(path.pathExtension.lowercased()),
              let info = try? path.resourceValues(forKeys: keys)
        else { return false }
        return info.isRegularFile == true && info.isSymbolicLink != true
      }
      paths = retained + paths.filter { !retained.contains($0) }
    }
    link.paths = Array(paths.prefix(50)).sorted { $0.path < $1.path }
    link.problem = cap ? .limit : nil
    link.status = cap ? "Лимит 50 · проверь состав" : "Авто · файлов \(paths.count)"
    return (link, true)
  }
}
extension Model {
  func setFolder(_ id: URL, paused: Bool) {
    // The open menu may predate a scan. Address the live link, not a snapshot
    // of its paths, counters and error state when the user opened the menu.
    guard let i = folders.firstIndex(where: { $0.id == id }), folders[i].paused != paused else { return }
    folders[i].paused = paused
    if !paused { Task { await refresh() } }
  }
  func exclude(_ file: URL) {
    let u =
      docs.first(where: { $0.url.standardizedFileURL.path == file.standardizedFileURL.path })?.url
      ?? file
    for i in folders.indices where folders[i].paths.contains(u)
        || u.standardizedFileURL.path.hasPrefix(folders[i].url.standardizedFileURL.path + "/") {
      folders[i].excluded.append(u)
      folders[i].paths.removeAll { $0 == u }
    }
    docs.removeAll { $0.url == u }
    if preview?.id == u {
      preview = nil
      close(.file)
    }
  }
  func prune() {
    docs.removeAll { doc in doc.managed == true && !folders.contains { $0.paths.contains(doc.url) }
    }
    if let preview, !docs.contains(where: { $0.url == preview.url }) {
      self.preview = nil
      close(.file)
    }
  }
  func cancelFolderRefresh() {
    scanID = UUID()
    folderJob?.cancel()
    folderJob = nil
    scanning = false
  }
  func refresh(force: URL? = nil) async {
    guard !scanning, !importing, !folders.isEmpty, host?.hasCurrentFile != false else { return }
    scanning = true
    let session = UUID()
    scanID = session
    defer {
      if session == scanID {
        folderJob = nil
        scanning = false
      }
    }
    for f in folders where !f.paused && (force == nil || force == f.url) {
      guard session == scanID, !Task.isCancelled else { return }
      guard folders.contains(f) else { continue }
      let before = docs
      let reader = knowledge?.folderText
      let workspaceFile = host?.url
      let job = Task.detached(priority: .utility) {
        await FolderScan(f, before, reader: reader, force: force != nil, workspaceFile: workspaceFile)
      }
      folderJob = job
      let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
      guard session == scanID, !Task.isCancelled, !job.isCancelled, host?.hasCurrentFile != false else { return }
      folderJob = nil
      guard let i = folders.firstIndex(of: f), !importing else { continue }
      if folders[i] != result.link { folders[i] = result.link }
      for var d in result.changed {
        if let j = docs.firstIndex(where: { $0.url == d.url }) {
          guard docs[j].revision == before.first(where: { $0.url == d.url })?.revision else { continue }
          d.preserveRevision(of: docs[j])
          docs[j] = d
        } else {
          docs.append(d)
        }
        if preview?.url == d.url { preview = d }
      }
    }
    if docs.contains(where: { doc in doc.managed == true && !folders.contains { $0.paths.contains(doc.url) } }) { prune() }
  }
  func connect(_ urls: [URL]) {
    for u in urls where !folders.contains(where: { $0.url.path == u.path }) {
      folders.append(LinkFolder(url: u))
    }
    Task { await refresh() }
  }
}
extension Library {
  func refreshFolders() async {
    for item in projects where !item.folders.isEmpty {
      guard !Task.isCancelled else { return }
      guard hasCurrentFile else { return }
      guard projects.contains(where: { $0 === item }) else { continue }
      await item.refresh()
    }
    if !Task.isCancelled { pruneInbox() }
  }
}

struct FolderRows: View {
  @Environment(Model.self) var m
  var body: some View {
    ForEach(m.folders) { f in
      HStack {
        Glyph("folder")
        VStack(alignment: .leading, spacing: 4) {
          Text(f.url.lastPathComponent).lineLimit(1).help(f.url.path)
          Text(f.summary).font(.system(size: 12.5)).foregroundStyle(UI.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer()
        Popup("Управление папкой") {
          Glyph("ellipsis").frame(width: 28, height: 28).hover()
        } items: {
          OptionRow("arrow.clockwise", "Проверить сейчас") { Task { await m.refresh(force: f.url) } }.disabled(
            f.paused || m.scanning)
          OptionRow(f.paused ? "play" : "pause", f.paused ? "Возобновить" : "Приостановить") {
            m.setFolder(f.id, paused: !f.paused)
          }
          OptionRow("folder", "Показать в Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([f.url])
          }
          OptionRow("minus.circle", "Отключить папку") {
            m.folders.removeAll { $0.id == f.id }
            m.prune()
          }
        }
      }.padding(10).background(UI.faint, in: RoundedRectangle(cornerRadius: 12))
    }
  }
}
