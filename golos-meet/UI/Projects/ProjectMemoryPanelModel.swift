import Foundation
import Combine

nonisolated struct MemoryPanelEntry: Identifiable, Sendable {
    let entry: MemoryHistoryEntry
    let head: MemoryHead?
    let ancestry: MemoryEvidenceState
    var id: UUID { entry.event.id }
    var usable: Bool { head?.usableAsCurrent == true && ancestry == .current }
    var replaced: Bool { !entry.supersededBy.isEmpty }
    var canAmend: Bool { !replaced && entry.event.action != .retraction }
    /// A draft can be parked while the same fact is edited through another
    /// route. Follow a verified, unbranched history to a live head. A missing
    /// link, a retraction or a changed source cannot grant a new write target.
    func currentReplacement(in rows: [Self]) -> MemoryEvent? {
        guard replaced else { return nil }
        var row = self
        var visited = Set<UUID>()
        while row.replaced {
            guard visited.insert(row.id).inserted, row.entry.supersededBy.count == 1,
                  row.entry.event.action == .assertion, row.entry.evidenceState == .current,
                  row.ancestry == .stale,
                  let next = rows.first(where: { $0.id == row.entry.supersededBy[0] }),
                  next.entry.event.projectID == entry.event.projectID else { return nil }
            row = next
        }
        guard row.usable, row.canAmend, row.entry.evidenceState == .current else { return nil }
        return row.entry.event
    }
    var needsSourceCheck: Bool {
        !replaced && (ancestry != .current || entry.evidenceState != .current)
    }
}
/// Local editor state survives preview invalidation. It never contains
/// a write lease or an approval and never leaves this project or window.
nonisolated struct MemoryEditForm {
    let event: MemoryEvent
    let retracting: Bool
    var text: String
    var earliest: Date
    var latest: Date
    var hasDecisionDate: Bool
    var decisionDate: Date
    // Match the civil days visible in the pickers. A difference in the
    // hidden time of day must not turn an automatic fact into a manual one.
    private static let utc: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()
    var cleanText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var changedText: Bool {
        cleanText != (retracting ? "" : event.statement.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    var changedDecision: Bool {
        (hasDecisionDate ? Self.utc.startOfDay(for: decisionDate) : nil) != event.decisionDate.map(Self.utc.startOfDay(for:))
    }
    var changedStart: Bool {
        guard let range = event.statement.deadline else { return false }
        return !Self.utc.isDate(earliest, inSameDayAs: range.earliest)
    }
    var changedEnd: Bool {
        guard let range = event.statement.deadline else { return false }
        return !Self.utc.isDate(latest, inSameDayAs: range.latest)
    }
    var invalidRange: Bool {
        !retracting && event.statement.kind == .deadline && Self.utc.startOfDay(for: earliest) > Self.utc.startOfDay(for: latest)
    }
    var hasChanges: Bool { changedText || (!retracting && (changedDecision || changedStart || changedEnd)) }
    var valid: Bool { hasChanges && !cleanText.isEmpty && !invalidRange }
}

/// Each window keeps only edited fields during navigation. Source text,
/// permissions, previews and write leases are always read again.
@MainActor final class MemoryEditDrafts {
    private struct Key: Hashable { let project: UUID; let recording: String? }
    private struct Changes {
        let eventID: UUID
        let retracting: Bool
        let text: String?
        let earliest: Date
        let latest: Date
        let hasDecisionDate: Bool
        let decisionDate: Date
    }
    private var pending: [Key: Changes] = [:]

    func keep(_ draft: MemoryEditForm, recording: String?) {
        guard draft.hasChanges else { return }
        pending[.init(project: draft.event.projectID, recording: recording)] = .init(
            eventID: draft.event.id, retracting: draft.retracting,
            text: draft.changedText ? draft.text : nil, earliest: draft.earliest, latest: draft.latest,
            hasDecisionDate: draft.hasDecisionDate, decisionDate: draft.decisionDate)
    }

    func take(project: UUID, recording: String?, rows: [MemoryPanelEntry]) -> MemoryEditForm? {
        let key = Key(project: project, recording: recording)
        guard let draft = pending[key], let row = rows.first(where: {
            $0.id == draft.eventID && $0.entry.event.projectID == project
        }) else { return nil }
        pending[key] = nil
        guard row.entry.evidenceState == .current, row.entry.event.action != .retraction,
              row.replaced ? row.currentReplacement(in: rows) != nil : row.ancestry == .current else { return nil }
        return .init(event: row.entry.event, retracting: draft.retracting,
                     text: draft.text ?? row.entry.event.statement.text,
                     earliest: draft.earliest, latest: draft.latest,
                     hasDecisionDate: draft.hasDecisionDate, decisionDate: draft.decisionDate)
    }
}

nonisolated struct MemoryCorrectionPreview: Identifiable, Sendable {
    let id: UUID
    let event: MemoryEvent
    let lease: MemoryLease
    let draft: MemoryDraft
    let stamp: String
}

/// The menu opens a specific project. Only a shared meeting or the global
/// library may offer a project choice. Every round-trip is revision checked.
@MainActor final class ProjectMemoryPanelModel: ObservableObject {
    @Published var projectID: UUID? {
        didSet {
            guard oldValue != projectID else { return }
            if projectID != nil, let oldValue, allowedProjects?.contains(oldValue) != false,
               let draft = editForm, draft.event.projectID == oldValue {
                drafts?.keep(draft, recording: meetingID)
            }
            editForm = nil
            savedID = nil
            invalidate()
            reload()
        }
    }
    @Published var filter = "" { didSet { if oldValue != filter { savedID = nil; invalidateActions() } } }
    @Published private(set) var projects: [KnowledgeProject] = []
    @Published private(set) var sourceTitles: [EmbeddingSourceKey:String] = [:]
    @Published private(set) var sourceOwners: [EmbeddingSourceKey:Set<UUID>] = [:]
    @Published private(set) var allowedProjects: Set<UUID>?
    @Published private(set) var heads: [MemoryPanelEntry] = []
    @Published private(set) var history: [MemoryPanelEntry] = []
    @Published private(set) var queue = MemoryQueueSnapshot()
    @Published private(set) var loading = false
    @Published private(set) var busy = false
    @Published private(set) var notice: String?
    @Published private(set) var stale = false
    @Published private(set) var headsLimited = false
    @Published private(set) var older: Int64?
    @Published private(set) var page: Int64?
    @Published private(set) var inspected: MemoryProvenance?
    @Published private(set) var meetingStarts: [String: Date] = [:]
    @Published private(set) var inspectedState: MemoryEvidenceState?
    @Published var editForm: MemoryEditForm?
    var drafts: MemoryEditDrafts?
    @Published private(set) var savedID: UUID?
    var savedEntry: MemoryHistoryEntry? { history.first(where: { $0.id == savedID })?.entry }
    var editingRow: MemoryPanelEntry? {
        guard let target = editForm?.event.id else { return nil }
        return (heads + history).first { $0.id == target }
    }
    var canReviewEdit: Bool {
        guard !stale, !loading, let row = editingRow else { return false }
        return row.canAmend && !row.needsSourceCheck
    }
    var replacement: MemoryEvent? {
        editingRow?.currentReplacement(in: heads + history)
    }
    @Published private(set) var correction: MemoryCorrectionPreview?
    @Published private(set) var request: MemoryUpdateRequest?
    @Published private(set) var relatedEvents: [MemoryEvent] = []
    @Published private(set) var retiredEvents: Set<UUID> = []
    @Published private(set) var linksLimited = false
    @Published private(set) var destination: KnowledgeSearchDestination?
    @Published private(set) var enabled: Bool
    @Published private(set) var provider: String
    let meetingID: String?
    let pinnedProject: UUID?
    let worker: ProjectMemoryQueueWorker
    private let store: ProjectStore
    private let journal: ProjectMemoryHistoryService
    private let reader: KnowledgeSearchSourceReader
    private var generation = UUID()
    private var operation: Task<Void,Never>?
    private var watching: Task<Void,Never>?
    private var polling: Task<Void,Never>?
    private var subscription: KnowledgeIndexSubscription?
    private var configuration: AnyCancellable?
    private var stamp: String?
    private var sending: UUID?
    private var previewJob: MemoryQueueJob?
    private var watchedSources: [MemorySourceReference] = []
    private var watchedIdentities: [String:String] = [:]
    private var active = false

    init(store: ProjectStore, worker: ProjectMemoryQueueWorker, meetingsRoot: URL, documentsRoot: URL,
         projectID: UUID? = nil, meetingID: String? = nil, enabled: Bool = true, provider: String = "OpenRouter",
         center: NotificationCenter? = nil, configuration: AnyPublisher<(Bool,String),Never>? = nil) {
        self.store = store; self.worker = worker; self.projectID = projectID; self.meetingID = meetingID
        self.pinnedProject = meetingID == nil ? projectID : nil
        self.enabled = enabled; self.provider = provider
        journal = .init(store:store,meetingsRoot:meetingsRoot,documentsRoot:documentsRoot)
        reader = .init(store:store,meetingsRoot:meetingsRoot,documentsRoot:documentsRoot)
        if let center {
            subscription = KnowledgeIndexSubscription(center:center) { [weak self] _ in
                Task { @MainActor [weak self] in guard let self, active else { return }; invalidate(); reload() }
            }
        }
        self.configuration = configuration?.sink { [weak self] value in
            guard let self else { return }
            if self.enabled != value.0 || self.provider != value.1 {
                self.enabled = value.0; self.provider = value.1; invalidateActions(); if active { reload() }
            }
        }
    }
    var visibleHeads: [MemoryPanelEntry] { heads.filter { matches($0.entry.event) } }
    var visibleHistory: [MemoryPanelEntry] { history.filter { matches($0.entry.event) } }
    var canSend: Bool { enabled && !busy && request.map { !$0.denied && worker.canApprovePreview($0.id) } == true }
    private func matches(_ event: MemoryEvent) -> Bool {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let statement = event.statement
        let conditions = statement.conditions.map { "\($0.key): \($0.value)" }
        let subject = statement.subject.hasPrefix("note:") ? "" : statement.subject
        let values = [statement.text, subject, statement.kind.panelTitle] + conditions
        return values.contains { $0.localizedCaseInsensitiveContains(needle) }
    }
    func refreshQueue(using read: (UUID) async throws -> MemoryQueueSnapshot) async {
        guard let project = projectID, !loading, !busy, active, !Task.isCancelled else { return }
        let token = generation
        let snapshot = (try? await read(project)) ?? .init(message: "Не удалось прочитать очередь проекта.")
        // The selected meeting can move between projects during the SQLite read.
        guard token == generation, active, !loading, !busy, !Task.isCancelled, projectID == project else { return }
        queue = snapshot
    }
    func start() {
        guard !active else { return }; active = true; reload()
        watching = Task { [weak self,worker] in
            for await _ in worker.updates() {
                guard !Task.isCancelled, let self, active else { break }
                if !busy && !loading { await changedIfNeeded() }
                await refreshQueue { [store] id in try await store.memoryQueueSnapshot(projectID: id) }
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(2)) } catch { break }
                guard let self, active else { break }; if !busy && !loading { await changedIfNeeded() }
            }
        }
    }
    func close() {
        if let form = editForm, form.event.projectID == projectID { drafts?.keep(form, recording: meetingID) }
        active = false; watching?.cancel(); polling?.cancel()
        editForm = nil; savedID = nil
        invalidateActions()
    }
    func invalidateActions() {
        generation = UUID(); operation?.cancel(); operation = nil; busy = false
        if let request { Task { [worker] in await worker.discardPreview(request.id) } }
        if let sending { Task { [worker] in await worker.cancelApproval(sending) } }
        request = nil; sending = nil; previewJob = nil
        inspected = nil; meetingStarts = [:]; inspectedState = nil; correction = nil; relatedEvents = []; retiredEvents = []; linksLimited = false; destination = nil
    }
    // The durable snapshot can still say "needsConsent" while the approved
    // request is in flight. Only override that specific batch in the panel.
    func isSending(_ job: MemoryQueueJob) -> Bool {
        guard busy, sending != nil, let previewJob, job.projectID == projectID else { return false }
        return job.id == previewJob.id && job.sequence == previewJob.sequence &&
            job.cycle == previewJob.cycle && job.generation == previewJob.generation
    }

    func permissionOwners(for job: MemoryQueueJob) -> Set<UUID> {
        (sourceOwners[job.source] ?? []).union([job.projectID])
    }

    func deniedOwnerNames(for job: MemoryQueueJob) -> [String] {
        let ids = permissionOwners(for: job)
        return projects.filter { ids.contains($0.id) && $0.cloudPolicy == .localOnly }.map(\.name)
    }

    private func invalidate() { invalidateActions(); heads = []; history = []; queue = .init(); sourceTitles = [:]; sourceOwners = [:]; stale = true; stamp = nil; watchedSources = [] }
    func reload(before: Int64? = nil) {
        readPage(before: before, retries: 2)
    }

    private func readPage(before: Int64?, retries: Int) {
        invalidateActions(); loading = true; notice = nil
        let id = generation, project = projectID
        operation = Task {
            do {
                let initial = try await store.memoryPanelStamp(), catalog = try await store.snapshot()
                try current(id)
                projects = catalog.projects
                if let pinnedProject {
                    let found = projects.contains { $0.id == pinnedProject }
                    allowedProjects = found ? [pinnedProject] : []
                    let expected = found ? pinnedProject : nil
                    if project != expected { projectID = expected; return }
                } else {
                    allowedProjects = meetingID.map { catalog.meetingProjects[$0] ?? [] }
                }
                if let project, (!projects.contains { $0.id == project } || allowedProjects?.contains(project) == false) {
                    projectID = nil; return
                }
                if project == nil {
                    heads = []; history = []; queue = .init(); stamp = initial; stale = false; loading = false
                    if let allowedProjects, allowedProjects.count == 1 { projectID = allowedProjects.first }
                    return
                }
                guard let project else { return }
                let sourceCatalog = try await store.knowledgeSearchCatalog(scope:.project(project))
                var titles: [EmbeddingSourceKey:String] = [:]
                for source in sourceCatalog.sources { titles[source.key] = await reader.title(source) }
                let h = try await journal.heads(projectID:project,limit:50)
                let rows = try await journal.history(projectID:project,beforeSequence:before,limit:50)
                var checkedHeads:[MemoryPanelEntry] = [], checkedHistory:[MemoryPanelEntry] = []
                for head in h.heads {
                    let state = try await store.memoryPanelAncestryState(head.entry.event.id)
                    checkedHeads.append(.init(entry:head.entry,head:head,ancestry:state))
                }
                for row in rows.entries {
                    let state = try await store.memoryPanelAncestryState(row.event.id)
                    checkedHistory.append(.init(entry:row,head:nil,ancestry:state))
                }
                let work = try await store.memoryQueueSnapshot(projectID:project)
                let references = Array(Dictionary((h.heads.map(\.entry.event) + rows.entries.map(\.event)).flatMap(\.sources).map { (fileKey($0),$0) },uniquingKeysWith:{ a,_ in a }).values)
                var identities: [String:String] = [:], unavailable: Set<String> = []
                for source in references {
                    let key = fileKey(source), identity = (try? await reader.identity(source.readerHit().source)) ?? "unavailable"
                    identities[key] = identity
                    if identity != source.fileStamp { unavailable.insert(key) }
                }
                // Do not absorb a mutation between the history read and watch
                // registration as a new baseline while displaying current data.
                func checked(_ row:MemoryPanelEntry) -> MemoryPanelEntry {
                    .init(entry:row.entry,head:row.head,ancestry:row.entry.event.sources.contains { unavailable.contains(fileKey($0)) } ? .unconfirmed : row.ancestry)
                }
                guard try await store.memoryPanelStamp() == initial else { throw ProjectMemoryError.stale }
                try current(id)
                heads = checkedHeads.map(checked); history = checkedHistory.map(checked); queue = work
                sourceTitles = titles; sourceOwners = Dictionary(uniqueKeysWithValues:sourceCatalog.sources.map { ($0.key,$0.owners) }); headsLimited = h.limited
                older = rows.nextBeforeSequence; page = before; stamp = initial; stale = false; loading = false
                watchedSources = references; watchedIdentities = identities
                if editForm == nil {
                    editForm = drafts?.take(project: project, recording: meetingID, rows: heads + history)
                }
            } catch {
                guard generation == id, !Task.isCancelled else { return }
                // Reconciliation can invalidate an in-progress read right after a save.
                // Discard the entire page, then read a fresh one. Never repeat a write
                // or carry a preview/approval across snapshots.
                if retries > 0, error as? ProjectMemoryError == .stale || error as? MemoryUpdateError == .stale {
                    readPage(before: before, retries: retries - 1)
                } else {
                    fail(error, id: id)
                    loading = false
                }
            }
        }
    }
    private func changedIfNeeded() async {
        let generationAtStart = generation
        do {
            // A denied request never holds a worker preview, but its full
            // explanation must stay on screen until the user dismisses it.
            if let request, !request.denied, !worker.hasPreview(request.id) { invalidate(); reload(); return }
            let token = generation, latest = try await store.memoryPanelStamp()
            var changed = latest != stamp
            for source in watchedSources {
                if ((try? await reader.identity(source.readerHit().source)) ?? "unavailable") != watchedIdentities[fileKey(source)] { changed = true; break }
            }
            guard token == generation, !busy, !loading else { return }
            guard changed else { return }
            // A prepared consent or manual draft is never discarded silently:
            // keep it and let the explicit CAS check reject it if it really
            // applies to changed data.
            if request != nil || correction != nil {
                stale = true
                if notice == nil { notice = "Контекст изменился. Перед отправкой проверьте подготовленное действие; при применении оно будет проверено заново." }
            } else { invalidate(); reload() }
        } catch {
            guard active, generationAtStart == generation else { return }
            invalidate(); notice = "Не удалось проверить актуальность памяти. Обновите панель."
        }
    }
    nonisolated private func fileKey(_ source:MemorySourceReference) -> String { source.key.rawValue + "|" + source.revision }
    private func current(_ id: UUID) throws { try Task.checkCancellation(); guard generation == id else { throw ProjectMemoryError.stale } }
    private func begin() -> UUID { invalidateActions(); busy = true; notice = nil; return generation }
    private func fail(_ error: Error, id: UUID) {
        guard generation == id else { return }
        invalidateActions()
        if error is CancellationError { notice = "Действие отменено." }
        else if error as? MemoryQueueError == .busy { notice = "Очередь завершает предыдущую операцию. Подготовьте контекст ещё раз после её завершения." }
        else if error as? ProjectMemoryError == .stale || error as? MemoryUpdateError == .stale || error is KnowledgeSearchError {
            stale = true; heads = []; history = []; notice = "Источник или память изменились. Обновите панель и повторите действие заново."
        } else { notice = "Не удалось выполнить действие. Память сохранена; проверьте источник, разрешения и настройки, затем обновите панель." }
    }
    func inspect(_ event: MemoryEvent) {
        guard !busy, event.projectID == projectID,
              (heads + history).contains(where:{ $0.id == event.id }) else { return }
        loadProof(event)
    }
    func inspectRelated(_ event:MemoryEvent) {
        guard !busy, relatedEvents.contains(where:{ $0.id == event.id }) else { return }
        loadProof(event)
    }
    private func loadProof(_ event:MemoryEvent) {
        let id = begin()
        operation = Task {
            do {
                let token = try await store.memoryPanelStamp()
                let proof = try await journal.provenance(eventID:event.id)
                let statuses = try await store.memoryReadStatus(proof.events)
                let links = Set(statuses.flatMap { $0.superseded + $0.conflicts }).subtracting([event.id])
                var related:[MemoryEvent] = []
                for link in links.sorted(by:{ $0.uuidString < $1.uuidString }).prefix(32) {
                    related.append(try await store.memoryEvent(link)); try current(id)
                }
                let state = try await store.memoryPanelAncestryState(event.id)
                var times: [String: Date] = [:]
                for ref in proof.sources where ref.key.kind == .meeting && ref.ownerProjectIDs.contains(event.projectID) {
                    try current(id)
                    if (try? await store.validateMemoryPanelSource(ref)) != nil {
                        times[ref.identity] = await reader.meetingStart(for: ref)
                    }
                }
                guard try await store.memoryPanelStamp() == token else { throw ProjectMemoryError.stale }
                try current(id)
                meetingStarts = times
                inspected = proof; inspectedState = state; relatedEvents = related; linksLimited = links.count > 32
                retiredEvents = Set(zip(proof.events,statuses).filter { !$0.1.superseded.isEmpty }.map { $0.0.id }); busy = false
            } catch { fail(error,id:id) }
        }
    }
    func open(_ source: MemorySourceReference) {
        guard !busy, inspected?.sources.contains(where:{ $0 == source }) == true else { return }
        // Preserve inspected ancestry while displaying a checked local source.
        let times = meetingStarts
        let proof = inspected, state = inspectedState, related = relatedEvents, retired = retiredEvents, limited = linksLimited, id = begin()
        operation = Task {
            do {
                try await store.validateMemoryPanelSource(source); try current(id)
                let hit = source.readerHit(), value = try await reader.read(hit,includePDF:true)
                try await store.validateMemoryPanelSource(source); try current(id)
                meetingStarts = times
                inspected = proof; inspectedState = state; relatedEvents = related; retiredEvents = retired; linksLimited = limited
                destination = .init(hit:hit,chunks:value.chunks,pdf:value.pdf,checkedAt:Date()); busy = false
            } catch { fail(error,id:id) }
        }
    }
    func back() { destination = nil }
    func dismissDetails() { invalidateActions() }
    func cancelAction() { invalidateActions(); notice = "Действие отменено. Для отправки подготовьте новый контекст." }
    /// A fresh exact batch preview is requested explicitly; the worker keeps at
    /// most one and the job pauses durably at .needsConsent until decided.
    func prepare(_ job: MemoryQueueJob) {
        guard enabled, !busy, job.projectID == projectID else { return }; let id = begin()
        operation = Task {
            var prepared: MemoryUpdateRequest?
            do {
                prepared = try await worker.preparePreview(job.sequence)
                try current(id)
                guard let prepared else { return }
                stamp = try await store.memoryPanelStamp(); try current(id)
                previewJob = job
                request = prepared; watchedSources = prepared.consumedSources
                watchedIdentities = Dictionary(prepared.consumedSources.map { (fileKey($0),$0.fileStamp) },uniquingKeysWith:{ a,_ in a }); busy = false
            } catch {
                if let prepared { await worker.discardPreview(prepared.id) }
                fail(error,id:id)
            }
        }
    }
    func send() {
        guard canSend, let pending = request else { return }
        let id = generation; busy = true; notice = nil
        sending = pending.id
        request = nil
        operation = Task {
            do {
                guard try await store.memoryPanelStamp() == stamp else { throw ProjectMemoryError.stale }
                try current(id)
                try await worker.approvePreview(pending.id); try current(id)
                sending = nil; previewJob = nil; busy = false; reload()
            } catch { await worker.discardPreview(pending.id); fail(error,id:id) }
        }
    }
    func cancel(_ job: MemoryQueueJob) {
        guard job.projectID == projectID, !busy else { return }; let id = begin()
        operation = Task {
            await worker.cancel(job.sequence)
            do { try current(id); busy = false; reload() } catch { fail(error,id:id) }
        }
    }
    func retry(_ job: MemoryQueueJob) {
        guard job.projectID == projectID, !busy else { return }; let id = begin()
        operation = Task {
            await worker.retry(job.sequence)
            do { try current(id); busy = false; reload() } catch { fail(error,id:id) }
        }
    }
    private var todayCivilDay: Date {
        let local = Calendar(identifier:.gregorian).dateComponents([.year,.month,.day],from:Date())
        var utc = Calendar(identifier:.gregorian); utc.timeZone = TimeZone(secondsFromGMT:0)!
        return utc.date(from:local) ?? utc.startOfDay(for:Date())
    }
    func edit(_ event: MemoryEvent, retract: Bool) {
        guard !busy, event.projectID == projectID, event.action != .retraction else { return }
        dismissDetails()
        savedID = nil
        let day = todayCivilDay
        editForm = .init(event: event, retracting: retract, text: retract ? "" : event.statement.text,
                         earliest: event.statement.deadline?.earliest ?? day,
                         latest: event.statement.deadline?.latest ?? day,
                         hasDecisionDate: event.decisionDate != nil, decisionDate: event.decisionDate ?? day)
    }
    func applyToReplacement() {
        guard let old = editForm, let next = replacement, !busy, !loading, !stale else { return }
        edit(next, retract: old.retracting)
        if old.changedText { editForm?.text = old.text }
        if old.changedStart { editForm?.earliest = old.earliest }
        if old.changedEnd { editForm?.latest = old.latest }
        if old.changedDecision {
            editForm?.hasDecisionDate = old.hasDecisionDate
            editForm?.decisionDate = old.decisionDate
        }
    }
    func reviewEdit() {
        guard let form = editForm, form.valid, canReviewEdit else { return }
        prepareCorrection(form.event, text: form.cleanText, retract: form.retracting,
                          earliest: form.earliest, latest: form.latest,
                          decision: form.hasDecisionDate && !form.retracting ? form.decisionDate : nil)
    }
    func discardEdit() {
        guard !busy else { return }
        editForm = nil
        invalidateActions()
    }

    /// Manual correction/retraction keeps the original event and its
    /// provenance; the draft is checked against the lease before any preview
    /// is shown, and the stamp is revalidated right before publishing.
    func prepareCorrection(_ event: MemoryEvent, text: String, retract: Bool, earliest: Date?, latest: Date?, decision: Date?) {
        guard event.projectID == projectID, event.action != .retraction, !busy, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        let id = begin()
        operation = Task {
            do {
                let lease = try await journal.beginCorrection(eventID:event.id,intentID:UUID())
                if !retract, event.statement.kind == .deadline, earliest == nil || latest == nil { throw ProjectMemoryError.invalid }
                guard earliest?.timeIntervalSince1970.isFinite != false, latest?.timeIntervalSince1970.isFinite != false, decision?.timeIntervalSince1970.isFinite != false else { throw ProjectMemoryError.invalid }
                // These controls edit civil days, matching extractor ISO days;
                // extracted/import instants remain separate and are never used.
                var calendar = Calendar(identifier:.gregorian); calendar.timeZone = TimeZone(secondsFromGMT:0)!
                let range = !retract && event.statement.kind == .deadline ? MemoryDateRange(earliest:calendar.startOfDay(for:earliest!),latest:calendar.startOfDay(for:latest!)) : nil
                let statement = MemoryStatement(subject:event.statement.subject,kind:event.statement.kind,conditions:event.statement.conditions,text:text,deadline:range)
                let draft = MemoryDraft(statement:statement,evidenceChunkIDs:Set(event.evidenceChunkIDs),decisionDate:decision.map { calendar.startOfDay(for:$0) },
                    links:retract ? [.init(targetID:event.id,kind:.retracts)] : [],action:retract ? .retraction : .assertion)
                guard retract || statement.deadline.map({ $0.earliest <= $0.latest }) != false else { throw ProjectMemoryError.invalid }
                try MemorySQL.validate(draft,lease:lease)
                let token = try await store.memoryPanelStamp(); try await store.validateMemoryLease(lease); try current(id)
                stamp = token; correction = .init(id:UUID(),event:event,lease:lease,draft:draft,stamp:token)
                watchedSources = lease.sources
                watchedIdentities = Dictionary(lease.sources.map { (fileKey($0),$0.fileStamp) },uniquingKeysWith:{ a,_ in a }); busy = false
            } catch { fail(error,id:id) }
        }
    }
    func publishCorrection() {
        guard !busy, let pending = correction else { return }; let id = generation; busy = true
        operation = Task {
            do {
                guard try await store.memoryPanelStamp() == pending.stamp else { throw ProjectMemoryError.stale }
                try current(id)
                let result = try await journal.publish([pending.draft],lease:pending.lease)
                try current(id)
                if editForm?.event.id == pending.event.id { editForm = nil }
                correction = nil
                await worker.changed(); try current(id)
                busy = false
                filter = ""
                savedID = result.eventIDs.first
                reload()
            } catch { fail(error,id:id) }
        }
    }
    deinit { operation?.cancel(); watching?.cancel(); polling?.cancel() }
}
