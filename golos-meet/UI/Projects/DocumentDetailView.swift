import SwiftUI
import AppKit
import WorkspaceKit

struct DocumentDetailView: View {
    let document: LibraryDocument
    var searchPhrase: String = ""
    let onBack: () -> Void
    @Environment(\.workspaceNavigation) private var visit
    @EnvironmentObject private var documents: DocumentLibrary
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.palette) private var p
    @State private var versions: [DocumentVersion] = []
    @State private var selectedVersionID: UUID?
    @State private var chunks: [KnowledgeChunk] = []
    @State private var focusedChunk: String?
    @State private var error: String?
    @State private var loading = false
    @State private var editingProjects = false

    private var selectedVersion: DocumentVersion? { versions.first { $0.id == selectedVersionID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button(action: onBack) {
                Label(visit == nil ? "Документы" : "Источники", systemImage: "chevron.left")
                    .padding(.vertical, 3).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(p.link)
                .accessibilityLabel(searchPhrase.isEmpty ? "К списку документов" : "К результатам поиска")
            Text(document.title).font(.system(size: 26, weight: .semibold)).foregroundStyle(p.ink)
            HStack(spacing: 10) {
                Text(document.projectIDs.isEmpty ? "Без проекта" : document.projectIDs.map { projects.displayName(for: $0) }.sorted().joined(separator: ", "))
                    .font(.system(size: 13)).foregroundStyle(p.muted)
                Button("Выбрать проекты") { editingProjects.toggle() }.buttonStyle(GhostButton())
                    .disabled(!projects.isReady)
                    .popover(isPresented: $editingProjects) {
                        DocumentProjectsPicker(document: document)
                    }
            }
            HStack {
                if selectedVersionID == document.currentVersion.id {
                    WorkspaceSourceButton(document: document.chatDocument).buttonStyle(PrimaryButton())
                }
                Button("Обновить файл") {
                    DocumentFilePicker.choose(multiple: false, updating: true, updatingDocumentTitle: document.title) { urls in
                        Task { await documents.queue.enqueue(urls: urls, projectIDs: [], targetID: document.id) }
                    }
                }.buttonStyle(GhostButton())
                Button("Открыть копию") { openCopy() }.buttonStyle(GhostButton()).disabled(selectedVersion == nil)
                Spacer()
            }
            DocumentVersionJobs(documentID: document.id, queue: documents.queue)
            if versions.count > 1 {
                if visit != nil {
                    HStack(spacing: 10) {
                        WorkspaceChoice("Просмотр версии", selection: $selectedVersionID,
                                        choices: versions.map { Optional($0.id) }, width: 334) { id in
                            versionTitle(id)
                        }.font(.system(size: 13))
                        if let selectedVersion {
                            Text(verbatim: selectedVersion.originalName)
                                .font(.system(size: 13)).foregroundStyle(p.muted)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                } else {
                    Picker("Просмотр версии", selection: $selectedVersionID) {
                        ForEach(versions) { version in
                            Text("\(versionTitle(version.id)) · \(version.originalName)").tag(Optional(version.id))
                        }
                    }.pickerStyle(.menu)
                }
            }
            if let error { Text(error).font(.system(size: 13)).foregroundStyle(p.danger) }
            if loading { ProgressView("Загружаю фрагменты…") }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if let selectedVersion {
                            if selectedVersion.id != document.currentVersion.id {
                                Text("Открыта предыдущая версия документа.")
                                    .font(.system(size: 13)).foregroundStyle(p.muted)
                            }
                            ForEach(selectedVersion.warnings, id: \.self) { warning in
                                Label(warning, systemImage: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(p.muted)
                            }
                            if selectedVersion.id == document.currentVersion.id,
                               !PDFScanGaps(selectedVersion.warnings).pages.isEmpty {
                                Text("Чтобы распознать пропущенные страницы, нажми «Обновить файл» и выбери тот же PDF.")
                                    .font(.system(size: 13)).foregroundStyle(p.muted)
                            }
                        }
                        ForEach(chunks) { chunk in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(location(chunk)).font(.system(size: 12, weight: .semibold)).foregroundStyle(p.muted)
                                Text(markedText(chunk)).font(.system(size: 14)).foregroundStyle(p.ink).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading).id(chunk.id)
                        }
                    }.padding(.vertical, 8)
                }.onChange(of: focusedChunk) { _, id in
                    if let id { scroll.scrollTo(id, anchor: .top) }
                }
            }
        }
        .padding(.horizontal, 56).padding(.top, 24).padding(.bottom, 20)
        .task(id: document.currentVersion) {
            do {
                let items = try await documents.store.versions(for: document.id)
                try Task.checkCancellation()
                let previouslySelected = versions.isEmpty ? visit?.documentVersionID : nil
                versions = items
                selectedVersionID = items.first { $0.id == previouslySelected }?.id ?? document.currentVersion.id
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
        .task(id: selectedVersion) {
            guard let id = selectedVersion?.id else { return }
            visit?.documentVersionID = id
            loading = true
            chunks = []
            focusedChunk = nil
            error = nil
            defer { if selectedVersionID == id { loading = false } }
            do {
                let result = try await documents.store.chunks(for: id).inPageOrder
                try Task.checkCancellation()
                chunks = result
                if id == document.currentVersion.id && !searchPhrase.isEmpty {
                    focusedChunk = result.first { SourceExcerpt.range(of: searchPhrase, in: $0.text) != nil }?.id
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    private func versionTitle(_ id: UUID?) -> String {
        guard let index = versions.firstIndex(where: { $0.id == id }) else { return "Выбери версию" }
        let current = id == document.currentVersion.id ? " · текущая" : ""
        let date = versions[index].importedAt.formatted(date: .abbreviated, time: .shortened)
        return "Версия \(versions.count - index) · \(date)\(current)"
    }

    private func markedText(_ chunk: KnowledgeChunk) -> AttributedString {
        var text = AttributedString(chunk.text)
        if chunk.id == focusedChunk, !searchPhrase.isEmpty,
           let range = text.range(of: searchPhrase, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) {
            text[range].inlinePresentationIntent = .stronglyEmphasized
            text[range].backgroundColor = p.link.opacity(0.16)
        }
        return text
    }

    private func location(_ chunk: KnowledgeChunk) -> String {
        KnowledgeSearchLocation.label(chunk)
    }

    private func openCopy() {
        guard let selectedVersion else { return }
        Task {
            do {
                let url = try await documents.importer.fileURL(for: selectedVersion)
                guard FileManager.default.fileExists(atPath: url.path), NSWorkspace.shared.open(url) else {
                    throw DocumentImportError.missingDocument
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct DocumentVersionJobs: View {
    @EnvironmentObject private var projects: ProjectLibrary
    @EnvironmentObject private var documents: DocumentLibrary
    let documentID: UUID
    @ObservedObject var queue: DocumentImportQueue
    var body: some View {
        if let job = queue.jobs.last(where: { $0.targetID == documentID }), job.state != .completed {
            ImportJobRow(job: job, queue: queue,
                         destination: ImportDestination(job: job, documents: documents.documents, projects: projects))
        }
    }
}

private struct DocumentProjectsPicker: View {
    let document: LibraryDocument
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var documents: DocumentLibrary
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.palette) private var p
    @State private var selected = Set<UUID>()
    @State private var saving = false
    @State private var warning: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Проекты документа").font(.system(size: 17, weight: .semibold))
            Text("Выбранные проекты получат доступ ко всем версиям документа. Без проекта он останется в общих источниках.")
                .font(.system(size: 13)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
            if projects.projects.isEmpty {
                Text("Сначала создай проект в боковом меню.").foregroundStyle(p.muted)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(projects.projects) { project in
                            let active = selected.contains(project.id)
                            Button {
                                if active { selected.remove(project.id) } else { selected.insert(project.id) }
                            } label: {
                                HStack {
                                    Image(systemName: "folder")
                                    Text(projects.displayName(for: project.id)).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if active { Image(systemName: "checkmark").foregroundStyle(p.link) }
                                }.padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
                                  .background(active ? p.selection : .clear, in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                }.frame(height: min(256, CGFloat(projects.projects.count) * 34))
            }
            if let warning { Text(warning).font(.system(size: 13)).foregroundStyle(p.danger) }
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.buttonStyle(GhostButton())
                Button("Сохранить") {
                    let original = document
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await documents.store.assignDocument(original, to: selected)
                            KnowledgeIndexEvents.post(.document(original.id))
                            KnowledgeIndexEvents.post(.projects)
                            dismiss()
                            await documents.reload()
                        } catch {
                            warning = error.localizedDescription
                            await documents.reload()
                        }
                    }
                }.buttonStyle(PrimaryButton()).disabled(selected == document.projectIDs || !projects.isReady)
            }
        }.padding(18).frame(width: 362).disabled(saving)
         .onAppear { selected = document.projectIDs }
    }
}
