import Foundation

/// MCP does not provide a compare-and-swap operation. Serialize this app's
/// clients for a board, then re-read before every mutation. Independent
/// external clients can still race in the server's read/write interval.
@MainActor private enum BoardLease {
  static var owners = Set<String>()
  static func acquire(_ board: String) async throws {
    while !owners.insert(board).inserted { try await Task.sleep(for: .milliseconds(60)) }
  }
}

extension Library {
  func refreshBoards(at now: Date = .now) async {
    guard !busy, !blocked else { return }
    retryRetiredKeys(at: now)
    for m in projects where m.constance?.periodic == true && m.canSync && !m.synchronizing {
      guard !Task.isCancelled else { return }
      guard now.timeIntervalSince(m.lastBoardAttempt ?? m.constance?.refreshed ?? .distantPast) >= 300 else { continue }
      m.lastBoardAttempt = now
      await m.syncNow()
    }
  }
}

extension Model {
  var canSync: Bool {
    guard !demo, !wasLinked || linked else { return false }
    guard let host else { return true }
    return !host.busy && !host.blocked && host.pendingDeletion == nil && host.projects.contains { $0 === self }
  }

  private func saveBoard(_ operation: () throws -> Void) throws {
    guard canSync else { throw ConstanceProblem.changed }
    let before = constance, cards = work, last = high, retired = priorBoards, inbox = host?.inboxSettings
    do {
      try operation()
      guard host?.persist() != false else { throw ConstanceProblem.saving }
    } catch {
      constance = before
      work = cards
      high = last
      priorBoards = retired
      if let inbox { host?.inboxSettings = inbox }
      throw error
    }
  }

  func connectBoard(_ config: ConstanceConfig, board: ConstanceBoard, key: String) throws {
    guard config.project == uid, canSync, !synchronizing, constance == nil,
          let vault = knowledge?.constance else { throw ConstanceProblem.changed }
    guard !key.clean.isEmpty else { throw ConstanceProblem.permission }
    var replica = ConstanceReplica(config: config)
    if let previous = priorBoards.first(where: { $0.config.account == config.account }) {
      replica.records = previous.records
      replica.ignored = previous.ignored
    }
    var updated = work, last = high
    try replica.merge(board, work: &updated, high: &last, now: .now)
    let owner = host
    guard owner?.reserveCatalogWrite() != false else { throw ConstanceProblem.changed }
    defer { owner?.releaseCatalogWrite() }
    let prior: Data?
    do {
      prior = try vault.read(config.account)
      try vault.write(Data(key.clean.utf8), config.account)
    } catch { throw ConstanceProblem.keychain }
    do {
      try saveBoard {
        work = updated
        high = last
        constance = replica
        priorBoards.removeAll { $0.config.account == config.account }
      }
      syncGeneration = UUID()
    } catch {
      try vault.write(prior, config.account)
      throw error
    }
  }

  func forgetConstanceKey(_ config: ConstanceConfig) throws {
    guard config.project == uid, let vault = knowledge?.constance else { throw ConstanceProblem.keychain }
    do { try vault.write(nil, config.account) } catch { throw ConstanceProblem.keychain }
  }

  func disconnectBoard() throws {
    guard canSync, var replica = constance, replica.config.project == uid else { throw ConstanceProblem.changed }
    guard let vault = knowledge?.constance else { throw ConstanceProblem.keychain }
    let owner = host
    guard owner?.reserveCatalogWrite() != false else { throw ConstanceProblem.changed }
    defer { owner?.releaseCatalogWrite() }
    let prior: Data?
    do { prior = try vault.read(replica.config.account) } catch { throw ConstanceProblem.keychain }
    syncGeneration = UUID()
    try forgetConstanceKey(replica.config)
    replica.active = false
    for id in replica.records.keys {
      // An uncertain create must be reconciled by marker even after reconnect.
      // Revoke every ordinary pending approval on disconnect.
      if replica.records[id]?.intent?.phase != .creating { replica.records[id]?.intent = nil }
    }
    do {
      try saveBoard {
        priorBoards.removeAll { $0.config.account == replica.config.account }
        priorBoards.append(replica)
        constance = nil
      }
    } catch {
      do { try vault.write(prior, replica.config.account) } catch { throw ConstanceProblem.keychain }
      throw error
    }
    syncError = nil
    syncMessage = nil
  }

  func boardAPI() throws -> ConstanceMCP {
    guard let link = constance, link.active, link.config.project == uid, canSync,
          let vault = knowledge?.constance else { throw ConstanceProblem.permission }
    let key: Data?
    do { key = try vault.read(link.config.account) } catch { throw ConstanceProblem.keychain }
    guard let key, let token = String(data: key, encoding: .utf8) else { throw ConstanceProblem.permission }
    return try ConstanceMCP(endpoint: link.config.endpoint, key: token)
  }

  func updateBoardKey(_ key: String, checked: ConstanceConfig, session: URLSession = ModelEndpoint.session) async throws {
    guard !synchronizing, canSync, constance?.config == checked, let vault = knowledge?.constance
    else { throw ConstanceProblem.changed }
    let pin = syncGeneration
    let service = try ConstanceMCP(endpoint: checked.endpoint, key: key, session: session)
    _ = try await service.board(checked.environment.id)
    guard !synchronizing, constance?.config == checked, syncGeneration == pin, canSync else { throw ConstanceProblem.changed }
    // A successful GET only proves that this token works. The user may have
    // disconnected the board in a second window since this one loaded it.
    let keyOwner = host
    guard keyOwner?.reserveCatalogWrite() != false else { throw ConstanceProblem.changed }
    defer { keyOwner?.releaseCatalogWrite() }
    let prior: Data?
    do {
      prior = try vault.read(checked.account)
      try vault.write(Data(key.clean.utf8), checked.account)
    } catch { throw ConstanceProblem.keychain }
    do {
      try saveBoard { constance?.credentialRevision = UUID() }
    } catch {
      do { try vault.write(prior, checked.account) } catch { throw ConstanceProblem.keychain }
      throw error
    }
    syncGeneration = UUID()
  }

  func approveBoardChange(_ review: ConstanceReplica.Review, grant: ConstanceGrant? = nil) throws {
    guard !synchronizing, var replica = constance, replica.config.project == uid else { throw ConstanceProblem.changed }
    try checkBoardGrant(grant, id: review.id)
    try replica.approve(review, work: work)
    replica.records[review.id]?.intent?.grantStamp = grant?.stamp
    try saveBoard { constance = replica }
  }

  /// Match an ambiguous response locally, preserving both sides for review.
  /// Compare both previews with the latest local snapshot before linking.
  func linkBoardCard(_ card: ConstanceCard, to item: ConstanceReplica.Review) throws {
    guard !synchronizing, var replica = constance, replica.config.project == uid,
          try replica.review(item.id, work: work) == item,
          var record = item.record, record.intent?.phase == .creating, record.intent?.receipt == nil,
          record.remote == nil, replica.unassigned?.contains(card) == true,
          !replica.records.values.contains(where: { $0.remoteID == card.id })
    else { throw ConstanceProblem.changed }
    let remote = try card.value(replica.config.mapping)
    record.remoteID = card.id
    record.remote = card
    record.intent = nil
    if remote == item.local {
      record.conflicted = nil
      record.base = remote
    } else { record.conflicted = true }
    replica.unassigned?.removeAll { $0.id == card.id }
    replica.ignored.remove(item.id)
    replica.records[item.id] = record
    try saveMatchDecision(replica)
  }

  /// An indeterminate POST is never repeated. It must not also prevent
  /// importing a card the user has explicitly identified as unrelated.
  func importSeparateCard(_ card: ConstanceCard, for item: ConstanceReplica.Review) throws {
    guard !synchronizing, var replica = constance, replica.active, replica.config.project == uid,
          try replica.review(item.id, work: work) == item, item.record?.needsIdentification == true,
          item.record?.intent?.phase == .creating, item.matches?.contains(card) == true,
          item.record?.intent?.heldBeforePost != true else { throw ConstanceProblem.changed }
    var updated = work, last = high
    try replica.importSeparately(card, work: &updated, high: &last)
    try saveBoard {
      work = updated
      high = last
      constance = replica
    }
    syncMessage = "Отдельная задача добавлена на этот Mac."
    syncError = nil
  }

  private func saveMatchDecision(_ snapshot: ConstanceReplica) throws {
    var replica = snapshot, updated = work, last = high
    try replica.settleMatches(work: &updated, high: &last)
    try saveBoard {
      if updated != work { work = updated }
      high = last
      constance = replica
    }
    syncMessage = nil
    syncError = nil
  }

  /// A different card may have appeared between the preview and this
  /// decision. A fresh GET must agree on every candidate and the local row.
  /// This only withdraws the approval. Sending requires another confirmation.
  func rejectBoardMatches(_ item: ConstanceReplica.Review, using api: any ConstanceAPI) async throws {
    guard item.record?.intent?.heldBeforePost == true, item.record?.intent?.phase == .creating,
          item.config == constance?.config else { throw ConstanceProblem.uncertain }
    try await syncBoard(using: api, sendApproved: false)
    try resolveBoardChange(item, keepingLocal: false)
  }

  /// Explicit inbound resolution. No external mutation, and no automatic
  /// deletion on missing rows. Retain local-only notes, links and subtasks.
  /// A board version says nothing about local subtasks or drafts. Bind
  /// destructive consent to the exact local consequences as well.
  struct BoardRemoval: Equatable {
    let task: Work
    let linkedTasks: [Int]
    let linkedChats: [Int]
    let linkedDraft: Bool
    var affected: Int { linkedTasks.count + linkedChats.count + (linkedDraft ? 1 : 0) }
  }

  func previewBoardRemoval(_ item: ConstanceReplica.Review) throws -> BoardRemoval {
    guard canSync, !synchronizing, item.reason == .remoteRemoval, item.peer == nil, item.record?.intent == nil,
          item.config.project == uid, try constance?.review(item.id, work: work) == item,
          let task = work.first(where: { $0.id == item.id }) else { throw ConstanceProblem.changed }
    let references: (Attachment) -> Bool = { $0.taskID == item.id && ($0.ownerID == nil || $0.ownerID == self.uid) }
    return BoardRemoval(task: task,
      linkedTasks: work.filter { $0.id != item.id && $0.links?.contains(where: references) == true }.map(\.id),
      linkedChats: threads.filter { $0.attachments.contains(where: references) }.map(\.id),
      linkedDraft: links.contains(where: references))
  }

  /// Restoring visibility never approves an outbound write. A lost POST
  /// can only be reconciled by its marker, receipt or a manual match.
  func resumeBoardTask(_ task: Work, on config: ConstanceConfig) throws {
    guard !synchronizing, var replica = constance, replica.active, config.project == uid,
          replica.config == config, replica.ignored.contains(task.id),
          work.first(where: { $0.id == task.id }) == task,
          replica.records[task.id]?.intent == nil else { throw ConstanceProblem.changed }
    if var record = replica.records[task.id] {
      if let marker = record.unconfirmedMarker, record.stoppedBeforePost != true, record.remote == nil {
        var checking = ConstanceReplica.Intent(wanted: try task.constanceFields(), expected: nil)
        checking.id = marker
        checking.phase = .creating
        checking.receipt = record.unconfirmedReceipt
        record.unconfirmedReceipt = nil
        record.intent = checking
        record.unconfirmedMarker = nil
      } else if let peer = record.remote, try peer.value(config.mapping) != task.constanceFields() {
        record.conflicted = true
      }
      replica.records[task.id] = record
    }
    replica.ignored.remove(task.id)
    try saveBoard { constance = replica }
    syncError = nil
    syncMessage = "Задача вернулась к сверке. Правки не отправлены."
  }

  func resolveBoardChange(_ item: ConstanceReplica.Review, keepingLocal: Bool,
                          confirming removal: BoardRemoval? = nil) throws {
    guard !synchronizing, var replica = constance, replica.config.project == uid,
          try replica.review(item.id, work: work) == item else { throw ConstanceProblem.changed }
    if var record = item.record, let intent = record.intent {
      if intent.phase == .creating {
        guard keepingLocal || (intent.heldBeforePost == true && intent.receipt == nil && record.remote == nil)
        else { throw ConstanceProblem.uncertain }
        record.unconfirmedMarker = intent.id
        record.unconfirmedReceipt = intent.receipt
        record.stoppedBeforePost = intent.heldBeforePost
        if keepingLocal { replica.ignored.insert(item.id) }
        else { replica.ignored.remove(item.id) }
      }
      record.intent = nil
      replica.records[item.id] = record
      try saveMatchDecision(replica)
      return
    }
    if keepingLocal {
      guard item.peer == nil else { throw ConstanceProblem.changed }
      // Keep the identity in case a collaborator restores the card.
      replica.ignored.insert(item.id)
      try saveBoard { constance = replica }
    } else if let value = item.peer {
      var updated = work
      if let i = updated.firstIndex(where: { $0.id == item.id }) {
        value.apply(to: &updated[i])
      } else {
        var card = Work(id: item.id, name: value.title, prefix: "T")
        value.apply(to: &card)
        updated.append(card)
      }
      replica.records[item.id]?.base = value
      replica.records[item.id]?.conflicted = nil
      try saveBoard { work = updated; constance = replica }
    } else {
      guard let removal, try previewBoardRemoval(item) == removal else { throw ConstanceProblem.changed }
      replica.records[item.id] = nil
      guard let index = work.firstIndex(where: { $0.id == item.id }) else { throw ConstanceProblem.changed }
      let oldThreads = threads, draft = taskDraft
      do { try saveBoard { removeTaskData(item.id, at: index); constance = replica } }
      catch { threads = oldThreads; taskDraft = draft; throw error }
      finishTaskRemoval(at: index)
    }
  }

  /// Only immutable, user-approved intents can cross this boundary. Fetch
  /// before every write, and commit the in-flight phase to disk first.
  func syncBoard(using api: any ConstanceAPI, sendApproved: Bool = true) async throws {
    guard !synchronizing, let start = constance, start.config.project == uid, start.active,
          canSync, api.endpoint == start.config.endpoint else { throw ConstanceProblem.changed }
    let pin = syncGeneration
    let membership = host?.membershipRevision
    let config = start.config
    synchronizing = true
    defer { synchronizing = false }
    let boardKey = config.endpoint.url.absoluteString + "/" + config.environment.id.uuidString
    try await BoardLease.acquire(boardKey)
    defer { BoardLease.owners.remove(boardKey) }

    func current() throws -> ConstanceReplica {
      try Task.checkCancellation()
      guard let link = constance, link.config == config, link.active, canSync, pin == syncGeneration,
            membership == host?.membershipRevision else { throw ConstanceProblem.changed }
      return link
    }

    func refresh() async throws -> ConstanceBoard {
      _ = try current()
      let board = try await api.board(config.environment.id)
      var replica = try current()
      var updated = work, last = high
      try replica.merge(board, work: &updated, high: &last, now: .now)
      try saveBoard {
        if work != updated { work = updated }
        high = last
        constance = replica
      }
      return board
    }

    var board = try await refresh()
    guard sendApproved else { return }
    var waiting = false, restricted = false
    nextCard: for id in start.records.keys.sorted() {
      guard let initial = start.records[id]?.intent else { continue }
      // One update and one move are the longest possible operation. Each
      // boundary re-reads the peer to detect a partial success or another edit.
      for _ in 0..<2 {
        var replica = try current()
        guard var record = replica.records[id], let intent = record.intent, intent.id == initial.id else { break }
        guard intent.phase == .queued else { waiting = true; break }
        // The user may have approved this offline. Never export a quote
        // after a revocation, even if the visible card did not change.
        let access: ConstanceGrant?
        do { access = try await boardGrant(id) }
        catch ConstanceProblem.restricted {
          _ = try current()
          restricted = true
          continue nextCard
        }
        guard try current() == replica else { throw ConstanceProblem.changed }
        guard access?.stamp == intent.grantStamp else {
          restricted = true
          continue nextCard
        }
        guard try work.first(where: { $0.id == id })?.constanceFields() == intent.wanted,
              record.remote == intent.expected else { throw ConstanceProblem.changed }
        let phase: ConstanceReplica.Intent.Phase
        if let value = intent.wanted {
          guard let to = config.mapping.outbound[value.stage],
                board.columns.contains(where: { $0.id == to }) else { throw ConstanceProblem.mapping }
          if let peer = intent.expected {
            var test = value
            test.stage = try peer.value(config.mapping).stage
            phase = try test != peer.value(config.mapping) ? .editing : .moving
          } else { phase = .creating }
        } else { phase = .deleting }
        record.intent?.phase = phase
        replica.records[id] = record
        try saveBoard { constance = replica }
        _ = try current()
        do {
          switch (phase, intent.expected, intent.wanted) {
          case (.creating, nil, let value?):
            guard let column = config.mapping.outbound[value.stage] else { throw ConstanceProblem.mapping }
            let created = try await api.create(value, column: column, marker: intent.id)
            guard created.metadata.marker == intent.id, created.columnId == column else { throw ConstanceProblem.uncertain }
            // The description can change on another device before our GET.
            // Persist the server ID while keeping the intent until verified.
            var receipt = try current()
            guard receipt.records[id]?.intent?.id == intent.id,
                  !receipt.records.contains(where: { $0.key != id && $0.value.remoteID == created.id })
            else { throw ConstanceProblem.uncertain }
            receipt.records[id]?.remoteID = created.id
            receipt.records[id]?.intent?.receipt = created.id
            try saveBoard { constance = receipt }
          case (.editing, let peer?, let value?):
            let edited = try await api.edit(peer.id, value: value, marker: peer.metadata.marker)
            guard edited.id == peer.id else { throw ConstanceProblem.uncertain }
          case (.moving, let peer?, let value?):
            guard let column = config.mapping.outbound[value.stage] else { throw ConstanceProblem.mapping }
            let end = board.tasks.filter { $0.columnId == column }.count
            try await api.move(peer.id, column: column, position: end)
          case (.deleting, let peer?, nil):
            try await api.delete(peer.id)
          default: throw ConstanceProblem.changed
          }
        } catch ConstanceProblem.permission {
          // A definite authentication refusal precedes tool invocation.
          var reset = try current()
          reset.records[id]?.intent?.phase = .queued
          try saveBoard { constance = reset }
          throw ConstanceProblem.permission
        } catch is CancellationError { throw CancellationError() }
          catch { throw ConstanceProblem.uncertain }
        board = try await refresh()
        if phase != .editing { break }
      }
      if try current().records[id]?.intent?.id == initial.id { waiting = true }
    }
    if restricted { throw ConstanceProblem.restricted }
    if waiting { throw ConstanceProblem.uncertain }
  }

  func syncNow(sendApproved: Bool = true) async {
    guard !synchronizing else { return }
    lastBoardAttempt = .now
    syncError = nil
    syncMessage = nil
    do {
      try await syncBoard(using: boardAPI(), sendApproved: sendApproved)
      let remaining = try constance?.reviews(for: work).filter { $0.reason != .new }.count ?? 0
      syncMessage = remaining == 0 ? "Сверка завершена" : "Требуют внимания · \(remaining)"
    } catch is CancellationError { return }
      catch {
        if let problem = error as? ConstanceProblem, [.permission, .keychain, .mapping].contains(problem) {
          constance?.periodic = false
        }
        if error as? ConstanceProblem == .uncertain, let board = constance,
           board.records.values.contains(where: { $0.intent?.heldBeforePost == true }) {
          syncMessage = "На доске есть новые карточки. Проверь совпадения перед отправкой."
        } else { syncError = (error as? ConstanceProblem ?? .unavailable).localizedDescription }
      }
  }
}
