import SwiftUI
import WorkspaceKit

struct MeetingsScreen: View {
    @Environment(\.workspaceMaterials) private var materials
    var scope: ProjectMeetingScope = .all
    var embedded = false
    var onSettings: (() -> Void)?
    /// Проектный вход «Вопросы» (#113): кнопка на странице проекта ведёт
    /// в Агента с предзаполненным контекстом проекта (замена экрана «Вопросов»).
    var onQuestions: (() -> Void)?
    /// Подмена принятого assignment store для изолированных проверок;
    /// в продакшене используется ProductionAssignments.shared.
    var assignmentsOverride: KnowledgeAssignments? = nil
    @Environment(\.palette) var p
    @EnvironmentObject var library: MeetingLibrary
    @EnvironmentObject var processor: MeetingProcessor
    @EnvironmentObject var recordingState: RecordingState
    @EnvironmentObject var projects: ProjectLibrary
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.workspaceNavigation) private var visit
    @State private var fallback = WorkspaceNavigation()
    private var navigation: WorkspaceNavigation { visit ?? fallback }
    private var selected: MeetingSummary? {
        guard let id = navigation.meetingID,
              scope == .all || (projects.isLoaded && projects.loadError == nil && scope.contains(id, snapshot: projects.snapshot))
        else { return nil }
        return library.summaries.first { $0.id == id }
    }
    @State private var mode: Mode = .feed
    private var query: String { navigation.meetingQuery }
    @State private var period: MeetingPeriod = .all
    @State private var refreshPulse = false   // разовый оборот, когда догонять нечего
    @State var showingDocuments = false
    private var showingMemory: Bool { navigation.showsMemory }
    @State private var confirmError: String?

    private var assignments: KnowledgeAssignments? { assignmentsOverride ?? ProductionAssignments.shared }

    private enum Mode: String, CaseIterable { case feed = "Лента", calendar = "Календарь" }

    private var filteredMeetings: [MeetingSummary] {
        MeetingFilter.apply(library.summaries.filter { scope.contains($0.id, snapshot: projects.snapshot) }, query: query, period: period, now: Date()) {
            library.searchText(for: $0)
        }
    }

    private var isFilterActive: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || period != .all
    }

    var body: some View {
        Group {
            if let m = selected {
                MeetingDetailView(backTitle: screenTitle, onSettings: onSettings, meeting: m) { navigation.meetingID = nil }
            } else {
                VStack(spacing: 0) {
                    header
                    if !showingDocuments && processor.busyMeetingsCount > 0 {
                        ProcessingBanner(count: processor.busyMeetingsCount)
                            .padding(.horizontal, 56).padding(.bottom, 8)
                    }
                    if showingDocuments {
                        DocumentContentView(scope: scope)
                    } else if scope != .all && (projects.isLoading || !projects.isLoaded || projects.loadError != nil) {
                        projectLibraryState
                    } else {
                        meetingContent
                    }
                }
            }
        }
        .projectMemoryRoute(isPresented:showingMemory) {
            ProjectMemoryEntry(projectID:questionProjectID,onBack:{ navigation.showsMemory = false },onSettings:onSettings)
        }
        .onAppear {
            if let value = navigation.showsDocuments { showingDocuments = value }
            if let value = navigation.meetingPeriod.flatMap(MeetingPeriod.init(rawValue:)) { period = value }
            if let value = navigation.meetingMode.flatMap(Mode.init(rawValue:)) { mode = value }
            library.reload()
        }
        .onChange(of: showingDocuments) { _, value in navigation.showsDocuments = value }
        .onChange(of: period) { _, value in navigation.meetingPeriod = value.rawValue }
        .onChange(of: mode) { _, value in navigation.meetingMode = value.rawValue }
        .task {
            // Входящие читают предложения из принятого assignment store (#45/#46).
            if scope == .inbox { assignments?.start() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                library.reload()
                Task { await projects.reload() }
            }
        }
        .onChange(of: processor.completedJobsCount) { _, _ in library.reload() }   // после каждой задачи — подтянуть статусы/заголовки
        .onChange(of: recordingState.live?.id) { _, _ in library.reload() }   // старт/стоп записи — показать/убрать живую карточку
    }

    private struct FeedFilter: Hashable {
        let query: String
        let period: MeetingPeriod
        let scope: ProjectMeetingScope
    }

    @ViewBuilder private var meetingContent: some View {
        let meetings = filteredMeetings
        let manual = scope != .inbox ? materials.filter { $0.isMeeting && $0.includes(query, after: period.cutoff(now: Date())) } : []
        if meetings.isEmpty && manual.isEmpty && isFilterActive {
            ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if meetings.isEmpty && manual.isEmpty && scope != .all {
            ContentUnavailableView(scope == .inbox ? "Пока нет встреч" : "В проекте пока нет встреч",
                                   systemImage: scope == .inbox ? "tray" : "folder",
                                   description: Text(scope == .inbox
                                       ? "Здесь появятся встречи, которым ещё не назначили проект."
                                       : "Откройте встречу в разделе «Встречи» и выберите её проекты."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch mode {
            case .feed:
                if scope == .inbox, let assignments {
                    InboxMeetingsFeed(assignments: assignments, meetings: meetings,
                                      confirmError: confirmError,
                                      onSelect: { navigation.meetingID = $0.id },
                                      onConfirm: { confirmProposal($0) })
                        .id(FeedFilter(query: query, period: period, scope: scope))
                } else {
                    MeetingFeedView(meetings: meetings, now: Date(), manual: manual) { navigation.meetingID = $0.id }
                        .id(FeedFilter(query: query, period: period, scope: scope))
                }
            case .calendar:
                MeetingCalendarView(meetings: meetings, manual: manual) { navigation.meetingID = $0.id }
            }
        }
    }

    /// Подтвердить предложение прямо с карточки Входящих: принятый store
    /// (`ProjectLibrary.assign`), встреча уходит в проект и исчезает из Входящих.
    private func confirmProposal(_ proposal: InboxMeetingProposal) {
        confirmError = nil
        Task {
            do {
                guard let assignments else { throw MeetingAssignmentError.stale }
                try await projects.confirm(proposal, using: assignments.evidence)
            } catch {
                confirmError = "Предложение изменилось. Открой встречу и проверь проект."
            }
        }
    }

    /// «Обновить»: перечитать ленту и поставить в очередь всё недоделанное.
    /// Пошла работа — стрелка крутится сама (пока `busyMeetingsCount > 0`).
    /// Догонять нечего — короткий отклик одним оборотом.
    private func runCatchUp() {
        library.reload()
        let insightsEnabled = MeetingProcessor.automaticSummariesEnabled
        processor.enqueueCatchUp(summaries: library.summaries, insightsEnabled: insightsEnabled)
        guard processor.busyMeetingsCount == 0 else { return }
        refreshPulse = true
        Task {
            try? await Task.sleep(for: .seconds(0.8))
            refreshPulse = false
        }
    }

    private var separateProjectTitle: Bool { embedded && questionProjectID != nil }

    private var headerTitle: some View {
        Text(screenTitle).font(embedded ? .system(size: 24) : .system(size: 26, weight: .semibold)).tracking(-0.3).foregroundStyle(p.ink)
            .lineLimit(2)
            .truncationMode(.tail)
            .layoutPriority(1)
    }

    @ViewBuilder private var projectActions: some View {
        ProjectMemoryOpenButton(title:"Память проекта",systemImage:"text.book.closed",identifier:"project.memory") { navigation.showsMemory = true }
        if !embedded, let onQuestions {
            Button(action: onQuestions) { Label("Вопросы", systemImage: "text.bubble") }
                .buttonStyle(GhostButton())
                .accessibilityIdentifier("project.questions")
                .help("Открыть Агента с контекстом проекта")
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            if separateProjectTitle {
                HStack(spacing: 10) {
                    headerTitle
                    Spacer(minLength: 4)
                    HStack { projectActions }.fixedSize()
                }
            }
            HStack {
                if !separateProjectTitle { headerTitle }
                if !separateProjectTitle { Spacer() }
                if scope != .all && !(embedded && scope == .inbox) {
                    if questionProjectID != nil {
                        if !separateProjectTitle { projectActions }
                    }
                    if embedded {
                        WorkspaceChoice("Материалы проекта", selection: $showingDocuments, choices: [false, true]) { $0 ? "Источники" : "Встречи" }
                    } else {
                    Picker("Содержимое", selection: $showingDocuments) {
                        Text("Встречи").tag(false)
                        Text(embedded ? "Источники" : "Документы").tag(true)
                    }.pickerStyle(.segmented).fixedSize().labelsHidden()
                }
                }
                if separateProjectTitle { Spacer() }
                if !showingDocuments {
                    if embedded {
                        WorkspaceChoice("Вид встреч", selection: $mode, choices: Mode.allCases) { $0.rawValue }
                    } else {
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).fixedSize().labelsHidden()
                    }
                    Button { runCatchUp() } label: {
                        SpinningArrow(active: processor.busyMeetingsCount > 0 || refreshPulse)
                    }
                    .buttonStyle(GhostButton())
                    .help("Обновить и догнать необработанные встречи")
                }
            }
            if scope == .inbox && !showingDocuments {
                // Клиентский путь Входящих (#114): объясняем путь прямо на экране.
                Text("Подтвердите предложенный проект или выберите его в карточке встречи.")
                    .font(.system(size: 13)).foregroundStyle(p.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !showingDocuments {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(p.muted2)
                        TextField("Поиск по встречам и расшифровкам", text: Binding(get: { query }, set: { navigation.meetingQuery = $0 }))
                            .textFieldStyle(.plain).font(.system(size: 13))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(p.selection.opacity(0.5)).clipShape(Capsule())
                    if embedded {
                        WorkspaceChoice("Период", selection: $period, choices: MeetingPeriod.allCases) { $0 == .all ? "За всё время" : $0.title }
                    } else {
                    Picker("", selection: $period) {
                        ForEach(MeetingPeriod.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).fixedSize().labelsHidden()
                    }
                }
            }
        }
        .padding(.horizontal, 56).padding(.top, 38).padding(.bottom, 8)
    }

    private var screenTitle: String {
        switch scope {
        case .all: return "Встречи"
        case .inbox: return embedded ? "Встречи без проекта" : "Входящие"
        case .project(let id): return projects.project(id)?.name ?? "Проект недоступен"
        }
    }

    private var questionProjectID: UUID? { if case .project(let id) = scope { id } else { nil } }

    @ViewBuilder private var projectLibraryState: some View {
        if let error = projects.loadError {
            ContentUnavailableView {
                Label("Библиотека проектов недоступна", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: {
                Button("Повторить") { Task { await projects.reload() } }.disabled(projects.isLoading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView("Загружаю проекты…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Стрелка «Обновить». Пока `active` — плавно и непрерывно крутится (один оборот за `period`
/// по таймеру `TimelineView`, без реверса и рывков); по завершении замирает вертикально.
private struct SpinningArrow: View {
    let active: Bool
    private let period = 0.9   // секунд на оборот

    var body: some View {
        TimelineView(.animation(paused: !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let angle = active ? (t.truncatingRemainder(dividingBy: period) / period) * 360 : 0
            Image(systemName: "arrow.clockwise")
                .rotationEffect(.degrees(angle))
        }
    }
}
