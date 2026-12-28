import SwiftUI
import WorkspaceKit
import AppKit
import UniformTypeIdentifiers

struct DocumentsScreen: View {
    var body: some View { DocumentContentView(scope: .all, showsTitle: true) }
}

struct DocumentContentView: View {
    let scope: ProjectMeetingScope
    var showsTitle = false
    @Environment(\.palette) private var p
    @EnvironmentObject private var documents: DocumentLibrary
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.workspaceNavigation) private var visit
    @State private var fallback = WorkspaceNavigation()

    var body: some View {
        @Bindable var navigation = visit ?? fallback
        DocumentListContent(scope: scope, showsTitle: showsTitle, selectedID: $navigation.documentID,
                            localSelection: $navigation.localSourceID, query: $navigation.documentQuery,
                            documents: documents, queue: documents.queue)
    }
}

/// Both stores keep their own identities and detail views. The sources list
/// presents one chronological feed regardless of how a file was added.
private enum SourceListItem: Identifiable {
    case document(LibraryDocument)
    case material(WorkspaceMaterial)
    enum Key: Hashable { case document(UUID), material(WorkspaceMaterial.ID) }
    var id: Key {
        switch self {
        case .document(let value): .document(value.id)
        case .material(let value): .material(value.id)
        }
    }
    var date: Date {
        switch self {
        case .document(let value): value.currentVersion.importedAt
        case .material(let value): value.date ?? .distantPast
        }
    }
}

extension LibraryDocument {
    var versionCountLabel: String {
        guard versionCount > 1 else { return "" }
        let unit = switch (versionCount % 100, versionCount % 10) {
        case (11...14, _): "версий"
        case (_, 1): "версия"
        case (_, 2...4): "версии"
        default: "версий"
        }
        return " · \(versionCount) \(unit)"
    }
}

private struct DocumentListContent: View {
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.workspaceMaterials) private var materials
    @Environment(\.workspaceImport) private var workspaceImport
    let scope: ProjectMeetingScope
    let showsTitle: Bool
    @Binding var selectedID: UUID?
    @Binding var localSelection: WorkspaceMaterial.ID?
    @Binding var query: String
    @ObservedObject var documents: DocumentLibrary
    @ObservedObject var queue: DocumentImportQueue
    @Environment(\.palette) private var p

    @State private var matches = [UUID: SourceExcerpt]()
    @State private var partial = false
    @State private var completed: Search?
    private struct Search: Equatable {
        let phrase: String
        let versions: [DocumentVersion]
    }
    private var phrase: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var search: Search {
        Search(phrase: phrase, versions: documents.documents(in: scope).map(\.currentVersion))
    }
    private func ownerNames(_ document: LibraryDocument) -> String {
        guard !document.projectIDs.isEmpty else { return "Без проекта" }
        return document.projectIDs.map { projects.displayName(for: $0) }.sorted().joined(separator: ", ")
    }
    private var visibleItems: [SourceListItem] {
        let ready = completed == search
        let query = phrase
        var results = materials.filter { $0.includes(query, after: nil) }.map(SourceListItem.material)
        for document in documents.documents(in: scope) {
            let version = document.currentVersion
            if query.isEmpty || document.title.localizedCaseInsensitiveContains(query)
                || version.originalName.localizedCaseInsensitiveContains(query)
                || ownerNames(document).localizedCaseInsensitiveContains(query)
                || (ready && matches[version.id] != nil) {
                results.append(.document(document))
            }
        }
        return results.sorted { $0.date > $1.date }
    }

    @ViewBuilder
    private func row(_ item: SourceListItem) -> some View {
        switch item {
        case .material(let material):
            WorkspaceMaterialRow(material, matching: phrase)
        case .document(let document):
            let version = document.currentVersion
            let owner = ownerNames(document)
            let versionLabel = document.versionCountLabel
            let filename = version.originalName == document.title ? "" : " · " + version.originalName
            WorkspaceSourceRow(document.title, subtitle: owner + filename + versionLabel,
                               date: version.importedAt, excerpt: completed == search ? matches[version.id] : nil) {
                selectedID = document.id
            }
        }
    }

    @ViewBuilder
    private var results: some View {
        let items = visibleItems
        if !phrase.isEmpty && completed != search {
            ProgressView("Ищу в документах…").controlSize(.small)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if !phrase.isEmpty && partial {
            Text("Не все документы удалось проверить.").foregroundStyle(p.muted)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if items.isEmpty && visibleJobRows.isEmpty && visibleFailures.isEmpty {
            if !phrase.isEmpty {
                ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass",
                    description: Text("Попробуй другое название или фразу из документа."))
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
            } else {
                ContentUnavailableView("Пока нет документов", systemImage: "doc.text",
                    description: Text("Перетащи сюда PDF, DOCX, изображение или текстовый файл. Копия и распознанный текст останутся на этом Mac."))
                    .frame(maxWidth: .infinity).padding(.vertical, 40)
            }
        }
        ForEach(items) { item in row(item) }
    }

    private func findText(_ request: Search) async {
        guard !request.phrase.isEmpty else { return }
        var results = [UUID: SourceExcerpt]()
        var incomplete = false
        do {
            try await Task.sleep(for: .milliseconds(200))
            for version in request.versions {
                let id = version.id
                try Task.checkCancellation()
                do {
                    let chunks = try await documents.store.chunks(for: id).inPageOrder
                    for chunk in chunks {
                        try Task.checkCancellation()
                        if let hit = SourceExcerpt(chunk.text, matching: request.phrase) {
                            results[id] = hit
                            break
                        }
                    }
                } catch { incomplete = true }
            }
            try Task.checkCancellation()
            matches = results
            partial = incomplete
            completed = request
        } catch { return }
    }
    private var searchField: some View {
        let request = search
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(p.muted)
            TextField("Поиск по названию и тексту источников", text: $query)
                .textFieldStyle(.plain).font(.system(size: 13))
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("Сбросить поиск")
            }
        }.padding(.horizontal, 12).padding(.vertical, 7)
         .background(p.selection.opacity(0.5), in: Capsule())
         .padding(.horizontal, 56).padding(.top, 14).padding(.bottom, 10)
         .task(id: request) { await findText(request) }
    }
    private func destination(for job: DocumentImportJob) -> ImportDestination {
        ImportDestination(job: job, documents: documents.documents, projects: projects)
    }
    private func jobOwners(_ job: DocumentImportJob) -> Set<UUID> {
        job.targetID.flatMap { target in documents.documents.first { $0.id == target }?.projectIDs } ?? job.projectIDs
    }
    private var visibleJobs: [DocumentImportJob] {
        queue.jobs.filter { job in
            let owners = jobOwners(job)
            switch scope {
            case .all: return true
            case .inbox: return owners.isEmpty
            case .project(let id): return owners.contains(id)
            }
        }
    }
    /// Прогресс-строки: провалы рендерятся отдельными транзиентными карточками.
    private var visibleJobRows: [DocumentImportJob] {
        visibleJobs.filter { !$0.state.isTerminal || (phrase.isEmpty && $0.state == .cancelled) }
    }
    /// Транзиентные карточки провала (issue #101): последние три провала сессии;
    /// история попыток из store в UI не возвращается.
    private var visibleFailures: [DocumentImportJob] {
        Array(queue.recentFailures.filter { job in
            let owners = jobOwners(job)
            switch scope {
            case .all: return true
            case .inbox: return owners.isEmpty
            case .project(let id): return owners.contains(id)
            }
        }.reversed())
    }

    var body: some View {
        Group {
            if let localSelection {
                WorkspaceLocalSourceDetail(id: localSelection, matching: phrase) { self.localSelection = nil }
            } else if let id = selectedID, let document = documents.documents(in: scope).first(where: { $0.id == id }) {
                DocumentDetailView(document: document, searchPhrase: phrase) { selectedID = nil }
            } else {
                VStack(spacing: 0) {
                    if workspaceImport == nil {
                        HStack {
                            if scope == .all && !showsTitle { Text("Источники").font(.system(size: 24)) }
                            if showsTitle { Text("Документы").font(.system(size: 26, weight: .semibold)).foregroundStyle(p.ink) }
                            Spacer()
                            Button { chooseFiles() } label: { Label("Добавить файлы", systemImage: "doc.badge.plus") }
                                .buttonStyle(PrimaryButton())
                                .disabled(!documents.isLoaded || documents.error != nil)
                        }
                        .padding(.horizontal, 56).padding(.top, showsTitle || scope == .all ? 38 : 12)
                    } else {
                        WorkspaceFolders()
                    }
                    if documents.isLoaded && documents.error == nil { searchField }
                    if let error = documents.error {
                        ContentUnavailableView {
                            Label("Документы недоступны", systemImage: "exclamationmark.triangle")
                        } description: { Text(error) } actions: {
                            Button("Повторить") { Task { await documents.reload() } }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if !documents.isLoaded {
                        ProgressView("Загружаю документы…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 3) {
                                if !visibleJobRows.isEmpty {
                                    ScrollView {
                                        VStack(spacing: 10) {
                                            ForEach(visibleJobRows.reversed()) { job in ImportJobRow(job: job, queue: queue, destination: destination(for: job)) }
                                        }
                                    }.frame(height: min(CGFloat(visibleJobRows.count) * 110, 220))
                                    Divider().padding(.vertical, 4)
                                }
                                ForEach(visibleFailures) { job in ImportFailureCard(job: job, queue: queue, destination: destination(for: job)) }
                                results
                            }.padding(.horizontal, 44).padding(.bottom, 32)
                        }
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard localSelection == nil, documents.isLoaded, documents.error == nil, !urls.isEmpty else { return false }
            if let selectedID, documents.documents(in: scope).contains(where: { $0.id == selectedID }) { return false }
            if let workspaceImport { workspaceImport(urls); return true }
            let owners: Set<UUID>
            if case .project(let id) = scope { owners = [id] } else { owners = [] }
            Task { await queue.enqueue(urls: urls, projectIDs: owners) }
            return true
        }
        .task { await documents.reload() }
        .onChange(of: documents.documents(in: scope).map(\.id)) { _, ids in
            if let selectedID, !ids.contains(selectedID) { self.selectedID = nil }
        }
        .onChange(of: queue.jobs.filter { $0.state.isTerminal }.map(\.id)) { _, _ in
            Task { await documents.reload() }
        }
    }

    private func chooseFiles() {
        let owners: Set<UUID>
        if case .project(let id) = scope { owners = [id] } else { owners = [] }
        DocumentFilePicker.choose(multiple: true) { urls in
            Task { await queue.enqueue(urls: urls, projectIDs: owners) }
        }
    }
}

/// Keep the retry destination visible even in the feed for all projects.
/// An update follows the document's current owners, not the open sidebar.
struct ImportDestination {
    let title: String
    let retry: String
    let dismiss: String
    let canRetry: Bool

    init(job: DocumentImportJob, documents: [LibraryDocument], projects: ProjectLibrary) {
        let target = job.targetID.flatMap { id in documents.first { $0.id == id } }
        let owners = target?.projectIDs ?? job.projectIDs
        let names = owners.map { projects.displayName(for: $0) }.sorted().joined(separator: ", ")
        let scope = owners.isEmpty ? "Без проекта" : names
        canRetry = job.targetID == nil || target != nil
        if let target {
            let duplicate = documents.contains {
                $0.id != target.id && $0.title == target.title && $0.projectIDs == owners
            }
            let suffix = duplicate ? " · \(target.id.uuidString.prefix(6))" : ""
            title = "\(scope) · Обновление «\(target.title)»\(suffix)"
        } else {
            title = canRetry ? "\(scope) · Новый файл" : "Документ для обновления недоступен"
        }
        retry = "Повторить импорт «\(job.url.lastPathComponent)». \(title)"
        dismiss = "Скрыть ошибку импорта «\(job.url.lastPathComponent)». \(title)"
    }
}

/// Транзиентная карточка провала импорта (issue #101): показывается один раз
/// в момент провала, исчезает после успешного повтора или «Убрать» (попытка
/// удаляется из store). Постоянного списка проваленных попыток в UI нет.
private struct ImportFailureCard: View {
    let job: DocumentImportJob
    @ObservedObject var queue: DocumentImportQueue
    let destination: ImportDestination
    @Environment(\.palette) private var p

    var body: some View {
        GCard {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(p.danger).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: job.url.lastPathComponent)
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                    Text(verbatim: destination.title).font(.system(size: 12)).foregroundStyle(p.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(job.message.isEmpty ? DocumentImportState.failed.title : job.message)
                        .font(.system(size: 12)).foregroundStyle(p.danger)
                }
                Spacer()
                Button("Повторить") { Task { await queue.retry(job.id) } }
                    .buttonStyle(GhostButton())
                    .disabled(!destination.canRetry).accessibilityLabel(destination.retry)
                Button("Убрать") { Task { await queue.dismissFailure(job.id) } }
                    .buttonStyle(GhostButton())
                    .accessibilityLabel(destination.dismiss)
            }.padding(12)
        }
    }
}

struct ImportJobRow: View {
    let job: DocumentImportJob
    @ObservedObject var queue: DocumentImportQueue
    let destination: ImportDestination
    @Environment(\.palette) private var p
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(job.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                Text(verbatim: destination.title).font(.system(size: 12)).foregroundStyle(p.muted)
                Text(job.cancelRequested && !job.state.isTerminal ? "Отменяю… Ожидаю завершения текущей операции." : job.state.title)
                    .font(.system(size: 12)).foregroundStyle(job.state == .failed ? p.danger : p.muted)
                if !job.state.isTerminal, job.state != .queued {
                    if let value = job.progress { ProgressView(value: value).frame(maxWidth: 360) }
                    else { ProgressView().controlSize(.small) }
                }
                if !job.message.isEmpty { Text(job.message).font(.system(size: 12)).foregroundStyle(p.muted) }
            }
            Spacer()
            if !job.state.isTerminal {
                Button("Отменить") { queue.cancel(job.id) }.buttonStyle(GhostButton()).disabled(job.cancelRequested)
                    .accessibilityLabel("Отменить импорт «\(job.url.lastPathComponent)». \(destination.title)")
            } else if job.state != .completed {
                Button("Повторить") { Task { await queue.retry(job.id) } }
                    .buttonStyle(GhostButton()).disabled(!destination.canRetry).accessibilityLabel(destination.retry)
            }
        }.padding(.vertical, 6)
    }
}

@MainActor
enum DocumentFilePicker {
    static func choose(multiple: Bool, updating: Bool = false, updatingDocumentTitle: String? = nil, onChoose: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.allowedContentTypes = DocumentImporter.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.prompt = updating ? "Обновить файл" : "Импортировать"
        panel.message = updating
            ? (updatingDocumentTitle.map { "Обновление «\($0)». " } ?? "") + "Новая версия будет доступна во всех проектах этого документа. Прежняя копия сохранится в истории."
            : "В библиотеку Голос будет сохранена локальная копия. Исходный файл останется без изменений."
        panel.begin { response in
            if response == .OK { onChoose(panel.urls) }
        }
    }
}
