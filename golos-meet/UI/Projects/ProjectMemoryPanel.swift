import SwiftUI
import WorkspaceKit

/// Local overview, history and corrections. Cloud updates have a separate
/// preview with the exact context and all source owners.
struct ProjectMemoryPanel: View {
    static func counted(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
        let ending = (11...14).contains(count % 100) ? 0 : count % 10
        return "\(count) " + (ending == 1 ? one : (2...4).contains(ending) ? few : many)
    }
    @ObservedObject var model: ProjectMemoryPanelModel
    @EnvironmentObject private var projects: ProjectLibrary
    @Environment(\.workspaceNavigation) private var navigation
    @Environment(\.palette) private var p
    var onBack: (() -> Void)?
    var onSettings: (() -> Void)?
    @State private var tab = "Обзор"
    @State private var policies = false
    @State private var owners: Set<UUID> = []

    init(model: ProjectMemoryPanelModel, onBack: (() -> Void)? = nil, onSettings: (() -> Void)? = nil, initialTab: String = "Обзор") {
        self.model = model; self.onBack = onBack; self.onSettings = onSettings; _tab = State(initialValue:initialTab)
    }
    var body: some View {
        Group {
            if let destination = model.destination {
                KnowledgeSourceView(destination:destination,onBack:model.back,backTitle:"К памяти проекта")
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        heading
                        if model.loading { ProgressView("Проверяем память и источники…").controlSize(.small) }
                        if let notice = model.notice { status("Требуется внимание",notice) }
                        if !model.loading {
                            if let preview = model.request { context(preview) }
                            else if let preview = model.correction { correctionPreview(preview) }
                            else if let form = Binding($model.editForm) { editor(form) }
                            else if let proof = model.inspected { details(proof) }
                            else if model.projectID != nil {
                                if let entry = model.savedEntry {
                                    HStack(spacing: 10) {
                                        Image(systemName: "checkmark.circle")
                                        Text(entry.event.action == .retraction ? "Запись отозвана" : "Изменение сохранено")
                                            .font(.system(size: 14, weight: .medium))
                                        Spacer(minLength: 0)
                                        Button("Показать запись") { model.inspect(entry.event) }
                                            .buttonStyle(GhostButton()).accessibilityIdentifier("memory.saved.open")
                                    }.accessibilityIdentifier("memory.saved")
                                }
                                controls
                                if tab == "Очередь" { jobs }
                                else if tab == "История" { history }
                                else { overview }
                            } else {
                                if model.pinnedProject != nil {
                                    status("Проект недоступен", "Вернись в чат и выбери проект ещё раз.")
                                } else if model.allowedProjects?.isEmpty == true {
                                    status("Встреча без проекта", "Открой «Проекты» в этой встрече и выбери, где сохранить её материалы.")
                                } else {
                                    status("Выбери проект", "У каждого проекта своя история решений.")
                                }
                            }
                        }
                        if model.busy && !showingBatchProgress {
                            HStack { ProgressView("Выполняем действие…").controlSize(.small); Button("Отменить действие") { model.cancelAction() }.buttonStyle(GhostButton()) }
                        }
                    }.padding(.horizontal,24).padding(.vertical,30)
                    .frame(maxWidth:812,alignment:.leading).frame(maxWidth:.infinity)
                }
            }
        }
        .background(p.content)
        .onAppear {
            if let saved = navigation?.memorySection, ["Обзор", "История", "Очередь"].contains(saved) { tab = saved }
        }
        .onChange(of: tab) { _, section in navigation?.memorySection = section }
        .foregroundStyle(p.ink)
        .sheet(isPresented:$policies) { ProjectCloudSettings(projectIDs:owners,initialID:model.projectID).environmentObject(projects) }
    }
    private var projectName: String? {
        guard let id = model.projectID, let item = model.projects.first(where: { $0.id == id }) else { return nil }
        let path = projects.path(for: id)
        return path.isEmpty ? item.name : path
    }
    private var heading: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let onBack {
                Button(action: onBack) { Label("К проекту", systemImage: "arrow.left") }
                    .buttonStyle(.plain).foregroundStyle(p.ink.opacity(0.75))
            }
            if let projectName, model.pinnedProject != nil || model.allowedProjects?.count == 1 {
                Label(projectName, systemImage: "folder")
                    .font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.72))
                    .lineLimit(2).accessibilityIdentifier("memory.project")
            } else if model.pinnedProject == nil && model.allowedProjects?.isEmpty != true {
                Menu {
                    ForEach(model.projects.filter { model.allowedProjects?.contains($0.id) != false }) { project in
                        Button {
                            model.projectID = project.id
                        } label: {
                            let name = projects.path(for: project.id)
                            Label(name.isEmpty ? project.name : name,
                                  systemImage: model.projectID == project.id ? "checkmark" : "folder")
                        }
                    }
                } label: {
                    HStack(spacing: 7) {
                        Label(projectName ?? "Выбрать проект", systemImage: "folder").lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 11))
                    }.padding(.horizontal, 10).frame(height: 30)
                        .background(p.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("memory.project")
            }
            HStack(spacing: 6) {
                Text("Память проекта").font(.system(size: 23, weight: .semibold))
                    .tracking(-0.3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if model.projectID != nil {
                    tool("lock", "Разрешения проекта") { openPolicies() }.disabled(model.loading || model.busy)
                }
                tool("arrow.clockwise", "Обновить память") { model.reload() }.disabled(model.busy || model.loading)
            }
        }
    }
    private func tool(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14)).frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(MemoryToolbarStyle()).help(title).accessibilityLabel(title)
    }
    private var controls: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 3) {
                ForEach(["Обзор", "История", "Очередь"], id: \.self) { section in
                    Button { tab = section; model.filter = "" } label: {
                        Text(section == "Очередь" ? "Обработка" : section)
                            .font(.system(size: 13.5, weight: tab == section ? .medium : .regular))
                            .lineLimit(1).padding(.horizontal, 11).frame(height: 30)
                    }.buttonStyle(MemoryToolbarStyle(selected: tab == section))
                        .accessibilityAddTraits(tab == section ? .isSelected : [])
                }
            }.accessibilityIdentifier("memory.tab")
            if tab != "Очередь" && (!model.heads.isEmpty || !model.history.isEmpty || !model.filter.isEmpty) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(p.ink.opacity(0.7))
                    TextField(tab == "Обзор" ? "Найти в обзоре" : "Найти на этой странице", text: $model.filter)
                        .textFieldStyle(.plain).accessibilityIdentifier("memory.filter")
                    if !model.filter.isEmpty {
                        tool("xmark", "Очистить поиск") { model.filter = "" }
                    }
                }.font(.system(size: 14)).padding(.horizontal, 11).frame(height: 36)
                    .background(p.ink.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
            }
            if model.stale { status("Данные изменились", "Обнови память перед следующим действием.") }
        }
    }
    private var overview: some View {
        VStack(alignment:.leading,spacing:16) {
            if model.heads.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "text.book.closed").font(.system(size: 28)).foregroundStyle(p.ink.opacity(0.6))
                    Text("Пока нет записей").font(.system(size: 18, weight: .semibold))
                    Text("Добавь документ через «Источники» → «Добавить файлы» или выбери запись встречи. Спроси о ней в чате и нажми на книгу под ответом со ссылкой.")
                        .font(.system(size: 14)).foregroundStyle(p.ink.opacity(0.8))
                        .multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: 430)
                    Text("Для файлов из подключённой папки и расшифровок, вставленных вручную, сначала сохрани текст отдельным документом проекта.")
                        .font(.system(size: 14)).foregroundStyle(p.ink.opacity(0.72))
                        .multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: 385)
                    if !model.enabled, let onSettings {
                        Button("Настроить обновление") { onSettings() }.buttonStyle(GhostButton()).padding(.top, 4)
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 42)
            }
            if model.queue.jobs.contains(where:{ $0.state == .insufficient }) { status("Некоторые материалы требуют проверки", "Для части фрагментов не хватило подтверждений. Подробности на вкладке «Обработка».") }
            if model.headsLimited { status("В обзоре 50 записей", "Ранние записи доступны в истории.") }
            if model.queue.jobs.contains(where:{ !$0.completeCoverage }) || model.queue.backpressured {
                status("Часть материалов ещё не обработана", "Обзор может быть неполным.")
                Button("Проверить обработку") { tab = "Очередь"; model.filter = "" }.buttonStyle(GhostButton())
            }
            ForEach(MemoryFactKind.panelKinds,id:\.rawValue) { kind in
                let values = model.visibleHeads.filter { $0.entry.event.statement.kind == kind }
                if !values.isEmpty {
                    GSectionHeader(kind.panelTitle)
                    ForEach(values) { row in event(row) }
                }
            }
            if !model.heads.isEmpty && model.visibleHeads.isEmpty { status("Совпадений нет","Попробуй другое слово или проверь историю.") }
        }
    }
    private var history: some View {
        VStack(alignment:.leading,spacing:14) {
            if model.older != nil || model.page != nil {
                Text("До 50 записей на странице. Поиск работает в пределах страницы.").font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.72))
            }
            if model.history.isEmpty { status("Пока нет изменений","Здесь сохраняются предыдущие версии и исправления.") }
            else if model.visibleHistory.isEmpty { status("Совпадений нет", "Проверь поисковую фразу или открой другую страницу.") }
            ForEach(model.visibleHistory) { row in event(row) }
            HStack {
                if model.page != nil { Button("К новым событиям") { model.reload() }.buttonStyle(GhostButton()) }
                if let older = model.older { Button("Более ранние события") { model.reload(before:older) }.buttonStyle(GhostButton()) }
            }
        }
    }
    private func event(_ row: MemoryPanelEntry) -> some View {
        let e = row.entry.event
        return GCard {
            VStack(alignment:.leading,spacing:8) {
                Text(e.action == .retraction ? "Отменено" : row.replaced ? "Предыдущая версия" : row.usable ? "Актуально" : row.head == nil ? "В истории" : "Требует проверки")
                    .font(.system(size:12,weight:.semibold)).foregroundStyle(row.usable ? p.link : p.ink)
                Text(e.statement.text).font(.system(size:14)).textSelection(.enabled)
                if let range = e.statement.deadline { Text(deadline(range)).font(.system(size:13,weight:.semibold)) }
                conditions(e.statement)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Версия " + String(row.entry.sequence))
                    dates(e)
                }.font(.system(size: 12.5)).foregroundStyle(p.ink.opacity(0.76))
                if let people = e.participants, !people.isEmpty {
                    Text("Участники · " + people.joined(separator: ", ")).font(.system(size: 13))
                }
                if e.statement.kind == .completionClaim { Text("Заявление о выполнении. Статус задачи в других сервисах не проверялся.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72)) }
                if let head = row.head, !head.conflictingEventIDs.isEmpty { Text("Какая версия актуальна? Сравни записи в разделе «Источники».").font(.system(size:12)).foregroundStyle(p.danger) }
                if row.needsSourceCheck {
                    Text("Не удалось подтвердить запись по её источникам. Голос не использует её в ответах.")
                        .font(.system(size: 12)).foregroundStyle(p.danger)
                }
                HStack(spacing: 7) {
                    Button("Источники") { model.inspect(e) }.buttonStyle(GhostButton()).accessibilityIdentifier("memory.inspect.\(e.id)")
                    if e.projectID == model.projectID && row.canAmend {
                        Button("Изменить") { edit(e,false) }.buttonStyle(GhostButton()).accessibilityIdentifier("memory.edit.\(e.id)")
                        Button("Отозвать запись") { edit(e,true) }.buttonStyle(GhostButton()).help("Оставить запись только в истории")
                    }
                }.disabled(model.busy)
            }.frame(maxWidth:.infinity,alignment:.leading).padding(14)
        }
    }
    private var showingBatchProgress: Bool {
        tab == "Очередь" && !model.loading && model.queue.jobs.contains { model.isSending($0) }
    }

    private var jobs: some View {
        VStack(alignment:.leading,spacing:14) {
            if !model.enabled {
                status("Обновление через модель выключено","То, что уже сохранено, доступно на этом Mac. Обновление через OpenRouter можно включить в настройках агента.")
            }
            if let onSettings { Button("Настройки агента",action:onSettings).buttonStyle(GhostButton()) }
            if let message = model.queue.message { status("Обработка",message) }
            if model.queue.backpressured { status("Список ограничен","Здесь видно до 256 материалов этого проекта. Остальные появятся по мере обработки.") }
            if model.queue.jobs.isEmpty { status("Заданий пока нет","После индексации новых материалов здесь появится ход обработки.") }
            ForEach(model.queue.jobs) { job in
                GCard {
                    VStack(alignment:.leading,spacing:9) {
                        Text(sourceTitle(job.source)).font(.system(size:14,weight:.semibold))
                        let inFlight = model.isSending(job)
                        if inFlight {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text("Обрабатываем выбранные фрагменты…")
                                    .font(.system(size: 13, weight: .medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }.accessibilityIdentifier("memory.queue.sending")
                        } else {
                            Text(job.state.panelTitle).font(.system(size:13,weight:.semibold))
                        }
                        Text("Готово \(job.completedChunks) из " + Self.counted(job.totalChunks, "фрагмента", "фрагментов", "фрагментов")).font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                        if inFlight {
                            Button("Отменить обработку") { model.cancelAction() }
                                .buttonStyle(GhostButton()).accessibilityIdentifier("memory.queue.cancelApproval")
                        } else if job.state == .insufficient {
                            let known = [MemoryQueueJob.mixedEvidence, MemoryQueueJob.noEvidence]
                            Text(known.contains(job.message) ? job.message : "Не все фрагменты удалось подтвердить.").font(.system(size:12))
                        } else if job.state == .denied {
                            let names = model.deniedOwnerNames(for: job)
                            let list = names.map { "«\($0)»" }.joined(separator: ", ")
                            Text(names.isEmpty ? "Проверь разрешения проектов, которым принадлежит материал." :
                                (names.count == 1 ? "Только локальная обработка в проекте " : "Только локальная обработка в проектах ") + list + ".")
                                .font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                        } else if !job.message.isEmpty {
                            Text(job.message.replacingOccurrences(of:"batch",with:"набор фрагментов")).font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                        }
                        if !inFlight && (job.state == .stale || job.state == .limited) {
                            if job.state == .stale {
                                Text("Проверь источники, исправь или отзови устаревшие записи. Предыдущие версии останутся в истории.")
                                    .font(.system(size: 13))
                            }
                            Button(job.state == .limited ? "Открыть историю" : "Проверить записи") {
                                model.filter = ""
                                tab = job.state == .limited ? "История" : "Обзор"
                                model.reload()
                            }.buttonStyle(GhostButton()).disabled(model.busy)
                                .accessibilityIdentifier("memory.queue.review")
                        }
                        if !inFlight {
                            VStack(alignment:.leading,spacing:8) {
                                if job.state == .needsConsent {
                                    Button("Просмотреть контекст") { model.prepare(job) }.buttonStyle(PrimaryButton()).disabled(!model.enabled || model.busy)
                                        .accessibilityIdentifier("memory.prepare.\(job.sequence)")
                                }
                                if [.failed,.limited,.cancelled,.waiting].contains(job.state) { Button("Повторить обработку") { model.retry(job) }.buttonStyle(GhostButton()).disabled(model.busy) }
                                if [.queued,.running,.partial,.backpressured,.needsConsent,.waiting].contains(job.state) { Button("Отменить обработку") { model.cancel(job) }.buttonStyle(GhostButton()).disabled(model.busy) }
                                if job.state == .denied { Button("Разрешения владельцев") { openPolicies(job) }.buttonStyle(GhostButton()).disabled(model.busy) }
                            }
                        }
                    }.padding(14).frame(maxWidth:.infinity,alignment:.leading)
                }
            }
        }
    }
    /// Full raw + derived context of this exact batch, shown before a one-time
    /// consent. Nothing is sent until the explicit per-part approval below.
    private func context(_ request: MemoryUpdateRequest) -> some View {
        VStack(alignment:.leading,spacing:16) {
            GSectionHeader("Выбранный контекст одной части")
            Text("Запрос получит \(model.provider). Состав запроса — " +
                 Self.counted(request.fragments.count, "исходный фрагмент", "исходных фрагмента", "исходных фрагментов") +
                 " и " + Self.counted(request.parents.count, "запись памяти", "записи памяти", "записей памяти") + ".")
                .font(.system(size: 13))
            Text("Размер запроса в JSON — " + Self.counted(request.payload.count, "символ", "символа", "символов") +
                 " · " + Self.counted(request.payload.utf8.count, "байт", "байта", "байт"))
                .font(.system(size: 12)).foregroundStyle(p.ink.opacity(0.72))
            Text("Передадим имя проекта, выбранные тексты, заголовки, локации и метаданные ниже. Скрытые исходные зависимости производной памяти не добавляются как сырой текст.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
            ForEach(request.checkpoint.projects) { owner in
                Text("\(owner.name) — \(owner.cloudPolicy.questionLabel)").font(.system(size:13,weight:.semibold))
            }
            ForEach(Array(request.fragments.enumerated()),id:\.element.id) { i,hit in
                VStack(alignment:.leading,spacing:6) {
                    Text("S\(i+1) · \(Self.sourceLabel(hit.source.key, hit.source.title, model.sourceTitles[hit.source.key], hit.source.document?.originalName)) · \(KnowledgeSearchLocation.label(hit.chunk))").font(.system(size:13,weight:.semibold))
                    Text("Дата источника неизвестна").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                    if let doc = hit.source.document { Text("Импорт: \(importDay(doc.importedAt)) — не дата решения").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72)) }
                    Text("Владельцы: " + owners(hit.source.owners,in:request)).font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                    Text(hit.chunk.text).font(.system(size:14)).textSelection(.enabled)
                }
                Divider()
            }
            ForEach(Array(request.parents.enumerated()),id:\.element.id) { i,e in
                VStack(alignment:.leading,spacing:6) {
                    Text("M\(i+1) · \(e.statement.kind.panelTitle)").font(.system(size:13,weight:.semibold))
                    Text(e.statement.text).font(.system(size:14)).textSelection(.enabled)
                    Text("Условия: " + e.statement.conditions.sorted { $0.key < $1.key }.map { $0.key + ": " + $0.value }.joined(separator:", ")).font(.system(size:12))
                    if let range = e.statement.deadline { Text(deadline(range)).font(.system(size:13,weight:.semibold)) }
                    Text("Владельцы производного контекста: " + owners(Set(e.ownerProjectIDs),in:request)).font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                    dates(e)
                }
                Divider()
            }
            Text("В основе ответа " + Self.counted(request.consumedSources.count, "фрагмент", "фрагмента", "фрагментов") +
                 ". Перед отправкой Голос проверит разрешения всех проектов, которым принадлежали и принадлежат источники.")
                .font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
            ForEach(Array(request.consumedSources.enumerated()),id:\.offset) { _,ref in Text(displayTitle(ref) + " · " + KnowledgeSearchLocation.label(ref.chunk)).font(.system(size:12)) }
            DisclosureGroup("Точный JSON запроса") { Text(request.payload).font(.system(size:11,design:.monospaced)).textSelection(.enabled) }
            if request.denied { status("Отправка запрещена","Один из владельцев выбрал локальную обработку. Разовое согласие не отменяет запрет.") }
            else {
                Text("Отмена остановит дальнейшую работу, но не отзывает уже отправленные данные.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
                Text("Разрешение действует только для этой точной части. Следующая часть, изменённый контекст и перезапуск потребуют нового согласия.").font(.system(size:13,weight:.semibold))
                if !model.canSend { Text("Очередь завершает другую операцию либо контекст изменился. Отправка сейчас недоступна.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72)) }
                Button("Разрешить отправку этой части") { model.send() }.buttonStyle(PrimaryButton()).disabled(!model.canSend)
                    .accessibilityIdentifier("memory.send")
            }
            Button("Отменить подготовку") { model.cancelAction() }.buttonStyle(GhostButton())
        }
    }
    private func details(_ proof: MemoryProvenance) -> some View {
        VStack(alignment:.leading,spacing:14) {
            Button(tab == "История" ? "К истории" : "К обзору") { model.dismissDetails() }.buttonStyle(GhostButton())
            GSectionHeader("Источники и цепочка зависимостей")
            if model.retiredEvents.contains(proof.rootEventID) {
                status("Предыдущая версия", "Запись заменили или отменили. Обновлённый вариант можно найти в истории.")
            } else if model.inspectedState != .current || proof.evidenceState != .current {
                status("Проверь источники", "Одна из записей изменилась или стала недоступна. Сверь её с исходным материалом.")
            }
            ForEach(proof.events) { e in
                VStack(alignment:.leading,spacing:8) {
                    Text(e.statement.text).font(.system(size:14,weight:.medium)).textSelection(.enabled)
                    if let range = e.statement.deadline {
                        Text(deadline(range)).font(.system(size: 13, weight: .semibold))
                    }
                    conditions(e.statement)
                    dates(e)
                    if e.id != proof.rootEventID && model.retiredEvents.contains(e.id) {
                        Text("Запись заменили или отменили. Проверь выводы, которые на неё опирались.")
                            .font(.system(size: 12)).foregroundStyle(p.danger)
                    }
                    Text("Проект: \(model.projects.first { $0.id == e.projectID }?.name ?? "Недоступен")").font(.system(size:12))
                    if e.projectID == model.projectID && e.action != .retraction && !model.retiredEvents.contains(e.id) {
                        VStack(alignment:.leading,spacing:8) {
                            Button("Исправить утверждение") { edit(e,false) }.buttonStyle(GhostButton())
                            Button("Отозвать запись") { edit(e,true) }.buttonStyle(GhostButton())
                        }.disabled(model.busy)
                    }
                    Divider()
                }
            }
            if !model.relatedEvents.isEmpty {
                GSectionHeader("Связанные изменения и противоречия")
                ForEach(model.relatedEvents) { related in
                    Button { model.inspectRelated(related) } label: { Label(related.statement.text,systemImage:"arrow.up.right") }
                        .buttonStyle(.plain).foregroundStyle(p.link).multilineTextAlignment(.leading).disabled(model.busy)
                }
            }
            if model.linksLimited { Text("Показано до 32 связанных событий. Остальные доступны в постраничной истории соответствующего проекта.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72)) }
            ForEach(Array(proof.sources.enumerated()),id:\.offset) { _,ref in
                VStack(alignment:.leading,spacing:5) {
                    Button { model.open(ref) } label: { Label(displayTitle(ref) + " · " + KnowledgeSearchLocation.label(ref.chunk),systemImage:"arrow.up.right") }.buttonStyle(.plain).foregroundStyle(p.link).disabled(model.busy)
                        .accessibilityIdentifier("memory.source.\(ref.chunk.id)")
                    Group {
                        if let start = model.meetingStarts[ref.identity] {
                            Text("Дата встречи · " + importDay(start))
                        } else if let date = ref.sourceDate {
                            Text("Дата источника · " + day(date))
                        } else if let doc = ref.document {
                            Text("Документ добавлен " + importDay(doc.importedAt))
                        } else {
                            Text("Дата встречи неизвестна")
                        }
                    }.font(.system(size: 13)).foregroundStyle(p.muted)
                }
            }
        }
    }
    private func edit(_ event: MemoryEvent,_ retract: Bool) { model.edit(event, retract: retract) }
    private func editor(_ form: Binding<MemoryEditForm>) -> some View {
        let draft = form.wrappedValue
        let event = draft.event, retracting = draft.retracting
        return VStack(alignment:.leading,spacing:14) {
            GSectionHeader(retracting ? "Отозвать запись" : "Изменить запись")
            if model.stale {
                Text("Твоя правка осталась в редакторе. Обнови память и проверь изменение ещё раз.")
                    .font(.system(size:14)).foregroundStyle(p.muted)
                Button("Обновить память") { model.reload() }.buttonStyle(GhostButton())
            } else if !model.canReviewEdit {
                if let replacement = model.replacement {
                    status("Запись уже изменилась", "Сравни черновик с новой версией перед сохранением.")
                    version("Сейчас в памяти", replacement.statement, decision: replacement.decisionDate)
                    Button("Продолжить с новой версией") { model.applyToReplacement() }
                        .buttonStyle(GhostButton()).accessibilityIdentifier("memory.edit.rebase")
                } else {
                    status("Версия недоступна", "Проверь историю записи и доступ к источникам. Текст черновика можно скопировать.")
                }
            } else {
                Text(event.statement.text).font(.system(size:14)).textSelection(.enabled)
                conditions(event.statement)
            }
            Text("Сохраним предыдущую версию и ссылки на источники. Модель не перезапишет твою правку.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
            TextField(retracting ? "Причина отзыва" : "Исправленный текст", text: form.text, axis: .vertical)
                .lineLimit(3...10).textFieldStyle(.plain).font(.system(size: 14)).padding(12)
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(p.fieldBorder))
                .accessibilityIdentifier("memory.edit.text")
            if event.statement.kind == .deadline && !retracting {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Срок с")
                        DatePicker("Срок с", selection: form.earliest, displayedComponents: .date).labelsHidden()
                            .accessibilityIdentifier("memory.edit.earliest")
                    }
                    GridRow {
                        Text("Срок по")
                        DatePicker("Срок по", selection: form.latest, displayedComponents: .date).labelsHidden()
                            .accessibilityIdentifier("memory.edit.latest")
                    }
                }.environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
                if draft.invalidRange { Text("Конец периода должен быть не раньше начала.").foregroundStyle(p.danger) }
            }
            if !retracting {
                Toggle("Дата решения известна",isOn:form.hasDecisionDate)
                if draft.hasDecisionDate { DatePicker("Дата решения",selection:form.decisionDate,displayedComponents:.date).environment(\.timeZone,TimeZone(secondsFromGMT:0)!) }
            }
            if draft.cleanText.isEmpty {
                Text(retracting ? "Укажи причину отзыва." : "Введи текст записи.").font(.system(size: 12)).foregroundStyle(p.ink.opacity(0.72))
            } else if !draft.hasChanges {
                Text("Текст и даты не изменились.").font(.system(size: 12)).foregroundStyle(p.ink.opacity(0.72))
            }
            Button("Проверить изменение") {
                model.reviewEdit()
            }.buttonStyle(PrimaryButton()).disabled(model.busy || !model.canReviewEdit || !draft.valid)
                .accessibilityIdentifier("memory.edit.prepare")
            Button(draft.hasChanges ? "Удалить черновик" : "Закрыть редактор") { model.discardEdit() }.buttonStyle(GhostButton())
        }.disabled(model.busy)
    }
    private func correctionPreview(_ preview: MemoryCorrectionPreview) -> some View {
        VStack(alignment:.leading,spacing:14) {
            GSectionHeader("Проверь изменение")
            version("Было", preview.event.statement, decision: preview.event.decisionDate)
            if preview.draft.action == .retraction {
                status("Причина отзыва", preview.draft.statement.text)
                Text("Запись останется в истории. Голос больше не будет использовать её для ответов.")
                    .font(.system(size: 13))
            } else {
                version("Станет", preview.draft.statement, decision: preview.draft.decisionDate)
            }
            Text("Перед сохранением на этом Mac ещё раз сверим запись с источниками. Статус задач не изменится.").font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
            ForEach(Array(preview.lease.sources.enumerated()),id:\.offset) { _,ref in Text(displayTitle(ref) + " · " + KnowledgeSearchLocation.label(ref.chunk)).font(.system(size:12)) }
            Button(preview.draft.action == .retraction ? "Отозвать запись" : "Сохранить изменение") { model.publishCorrection() }.buttonStyle(PrimaryButton()).disabled(model.busy).accessibilityIdentifier("memory.edit.commit")
            if model.editForm != nil {
                Button("К редактированию") { model.invalidateActions() }
                    .buttonStyle(GhostButton()).disabled(model.busy).accessibilityIdentifier("memory.edit.back")
            }
            Button("Отменить изменение") { model.discardEdit() }.buttonStyle(GhostButton()).disabled(model.busy)
        }
    }
    private func version(_ title: String, _ statement: MemoryStatement, decision: Date?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.muted)
            Text(statement.text).font(.system(size: 14)).textSelection(.enabled)
            conditions(statement)
            if let range = statement.deadline { Text(deadline(range)).font(.system(size: 13, weight: .medium)) }
            Text(decision.map { "Решение от " + day($0) } ?? "Дата решения не указана")
                .font(.system(size: 13)).foregroundStyle(p.ink.opacity(0.72))
        }
    }
    @ViewBuilder private func conditions(_ statement: MemoryStatement) -> some View {
        if !statement.conditions.isEmpty {
            Text("Условия: " + statement.conditions.sorted { $0.key < $1.key }.map { $0.key + ": " + $0.value }.joined(separator:"; "))
                .font(.system(size:12)).foregroundStyle(p.ink.opacity(0.72))
        }
    }
    private func dates(_ event: MemoryEvent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let dayValue = event.decisionDate { Text("Решение от " + day(dayValue)) }
            let date = event.extractedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Locale(identifier: "ru_RU")))
            Text((event.origin == .manual ? "Сохранено вручную" : "Добавлено моделью") + " · " + date)
        }.font(.system(size: 12.5)).foregroundStyle(p.ink.opacity(0.72))
    }
    private func deadline(_ range: MemoryDateRange) -> String {
        let start = day(range.earliest), end = day(range.latest)
        return "Срок " + (start == end ? start : start + " – " + end)
    }
    private func day(_ value: Date) -> String { value.formatted(Date.FormatStyle(date:.abbreviated,time:.omitted,locale:Locale(identifier:"ru_RU"),timeZone:TimeZone(secondsFromGMT:0)!)) }
    private func importDay(_ value: Date) -> String { value.formatted(Date.FormatStyle(date:.abbreviated,time:.omitted).locale(Locale(identifier:"ru_RU"))) }
    private func status(_ title: String,_ detail: String) -> some View {
        VStack(alignment:.leading,spacing:6) { Text(title).font(.system(size:15,weight:.semibold)); Text(detail).font(.system(size:13)).foregroundStyle(p.ink.opacity(0.72)) }.frame(maxWidth:.infinity,alignment:.leading)
    }
    static func sourceLabel(_ source: EmbeddingSourceKey, _ candidates: String?...) -> String {
        for name in candidates {
            if let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines),
               !trimmed.isEmpty, trimmed != source.externalID, UUID(uuidString: trimmed) == nil {
                return trimmed
            }
        }
        return source.kind == .meeting ? "Встреча" : "Документ"
    }

    private func displayTitle(_ ref: MemorySourceReference) -> String {
        Self.sourceLabel(ref.key, ref.title, model.sourceTitles[ref.key], ref.document?.originalName)
    }

    private func sourceTitle(_ source: EmbeddingSourceKey) -> String {
        let ref = model.heads.lazy.flatMap { $0.entry.event.sources }.first { $0.key == source }
        return Self.sourceLabel(source, model.sourceTitles[source], ref?.title, ref?.document?.originalName)
    }
    private func openPolicies(_ job: MemoryQueueJob? = nil) {
        if let job {
            owners = model.permissionOwners(for: job)
        } else {
            let raw = Set(model.sourceOwners.values.flatMap { $0 })
            owners = model.request?.ownerProjectIDs ?? Set(model.heads.flatMap { $0.entry.event.ownerProjectIDs }).union(raw).union(model.projectID.map { [$0] } ?? [])
        }
        // A policy change invalidates a prepared consent, so cancel it with an
        // explicit notice; without a pending action, close quietly.
        if model.request != nil || model.correction != nil || model.busy { model.cancelAction() } else { model.invalidateActions() }
        policies = true
    }
    private func owners(_ ids: Set<UUID>,in request: MemoryUpdateRequest) -> String { request.checkpoint.projects.filter { ids.contains($0.id) }.map { $0.name + " — " + $0.cloudPolicy.questionLabel }.joined(separator:"; ") }
}

extension MemoryFactKind {
    static var panelKinds: [Self] { [.decision,.agreement,.promise,.risk,.deadline,.openQuestion,.completionClaim] }
    var panelTitle: String { switch self { case .decision:"Решения"; case .promise:"Обещания"; case .risk:"Риски"; case .agreement:"Договорённости"; case .deadline:"Сроки и изменения"; case .openQuestion:"Открытые вопросы"; case .completionClaim:"Заявления о выполнении" } }
}
extension MemoryQueueState {
    var panelTitle: String {
        switch self {
        case .queued:"В очереди"; case .running:"Обрабатывается"; case .partial:"Частично обработан"; case .backpressured:"Ждёт свободного места"
        case .waiting:"Ждёт источник или индекс"; case .denied:"Облако запрещено владельцем"; case .needsConsent:"Нужно разовое согласие"
        case .completed:"Все фрагменты обработаны"; case .insufficient:"Недостаточно оснований"; case .failed:"Ошибка обработки"
        case .limited:"Достигнут безопасный лимит"; case .cancelled:"Отменено"; case .stale:"Устаревший контекст"
        }
    }
}

private struct MemoryToolbarStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(GButtonFeedback(kind: .toolbar(selected: selected), pressed: configuration.isPressed))
    }
}
