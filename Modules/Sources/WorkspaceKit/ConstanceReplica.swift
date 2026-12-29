import Foundation

/// A three-way merge for one explicit project/environment pair. The base is
/// the last agreed representation. A missing remote row never deletes a task.
struct ConstanceReplica: Equatable, Codable, Sendable {
  struct Record: Equatable, Codable, Sendable {
    var remoteID: UUID?
    // If the user stops waiting for a lost acknowledgement, leave a
    // tombstone so a late response can never import another copy.
    var unconfirmedMarker: UUID?
    // remoteID can still be the old, deleted card during a restore. Only
    // the ID actually returned by this POST proves the new card's identity.
    var unconfirmedReceipt: UUID?
    var needsIdentification: Bool {
      guard remote == nil else { return false }
      if let intent { return intent.phase == .creating && intent.receipt == nil }
      return unconfirmedMarker != nil && unconfirmedReceipt == nil && stoppedBeforePost != true
    }
    // nil also covers old journals: never infer that a POST was safe to replay.
    var stoppedBeforePost: Bool?
    var conflicted: Bool?
    var base: ConstanceFields?
    var remote: ConstanceCard?
    var intent: Intent?
  }

  struct Intent: Equatable, Codable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable { case queued, creating, editing, moving, deleting }
    var id = UUID()
    let wanted: ConstanceFields?
    var expected: ConstanceCard?
    var phase = Phase.queued
    var approvedAt = Date()
    // This device has not attempted the POST. An indeterminate POST has
    // strictly different recovery options, including after an upgrade.
    var heldBeforePost: Bool?
    var receipt: UUID?
    var grantStamp: Data?
  }

  /// A confirmation sheet is an immutable preview. Never derive a fresh
  /// outgoing operation from a stale button after data changes.
  struct Review: Identifiable, Equatable, Sendable {
    let config: ConstanceConfig
    let id: Int
    let code: String
    let local: ConstanceFields?
    let record: Record?
    let links: [Attachment]
    let peer: ConstanceFields?
    let matches: [ConstanceCard]?
    let reason: Reason
    struct PossibleMatch: Equatable, Sendable, Identifiable {
      let id: Int
      let marker: UUID
      let code: String
      let title: String?
      let approvedTitle: String?
    }
    // Each decision to import an unrelated card must hold for all outstanding
    // creates, including those left on this Mac by another review.
    var otherMatches: [PossibleMatch] = []
    var status: String {
      if record?.intent?.heldBeforePost == true {
        return matches?.isEmpty == false ? "Выбери карточку" : "Проверь совпадения"
      }
      return reason.rawValue
    }
    enum Reason: String, Sendable {
      case new = "Только в Голосе"
      case modified = "Изменено в Голосе"
      case localRemoval = "Удалено в Голосе"
      case remoteRemoval = "Нет на доске"
      case conflict = "Изменено с двух сторон"
      case approved = "Ожидает отправки"
      case unknown = "Проверяем отправку"
    }
  }

  let config: ConstanceConfig
  var active = true
  var periodic = false
  var columns: [ConstanceColumn] = []
  var records = [Int:Record]()
  var ignored = Set<Int>()
  var unassigned: [ConstanceCard]?
  var refreshed: Date?
  // A random revision invalidates stale windows without storing any token data.
  var credentialRevision: UUID?
  var queued: Int { records.values.filter { $0.intent != nil }.count }

  var activity: [String] {
    let intents = records.values.compactMap(\.intent)
    let ready = intents.filter { $0.phase == .queued }.count
    let held = intents.filter { $0.phase == .creating && $0.heldBeforePost == true }.count
    let uncertain = intents.count - ready - held
    var parts = [String]()
    if ready > 0 { parts.append("К отправке · \(ready)") }
    if held > 0 {
      let action = unassigned?.isEmpty == false ? "Выбери карточку" : "Проверь совпадения"
      parts.append("\(action) · \(held)")
    }
    if uncertain > 0 { parts.append("Без подтверждения · \(uncertain)") }
    return parts
  }

  func review(_ id: Int, work: [Work]) throws -> Review? {
    let local = Dictionary(work.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    guard local.count == work.count else { throw ConstanceProblem.invalid }
    return try review(id, local: local[id], possible: possibleMatches(local))
  }

  // Keep the marker for a delayed receipt even when its deliberately excluded
  // local copy was deleted. An invisible tombstone cannot resolve a match.
  private func mayClaim(_ row: Record, id: Int, present: Bool) -> Bool {
    row.needsIdentification && (present || !ignored.contains(id))
  }

  private func possibleMatches(_ local: [Int:Work]) -> [Review.PossibleMatch] {
    guard unassigned?.isEmpty == false else { return [] }
    return records.compactMap { id, row in
      guard mayClaim(row, id: id, present: local[id] != nil),
            let marker = row.intent?.id ?? row.unconfirmedMarker else { return nil }
      return Review.PossibleMatch(id: id, marker: marker, code: local[id]?.code ?? "T-\(id)",
                                  title: local[id]?.name, approvedTitle: row.intent?.wanted?.title)
    }.sorted { $0.id < $1.id }
  }

  private func review(_ id: Int, local task: Work?, possible: [Review.PossibleMatch]) throws -> Review? {
    guard !ignored.contains(id) else { return nil }
    let current = try task?.constanceFields()
    let record = records[id]
    let peer = try record?.remote?.value(config.mapping)
    let reason: Review.Reason
    if let intent = record?.intent {
      reason = intent.phase == .queued ? .approved : .unknown
    } else if current == peer { return nil }
    else if record?.remoteID == nil { reason = .new } else if peer == nil { reason = .remoteRemoval }
    else if record?.conflicted == true || peer != record?.base { reason = .conflict }
    else if current == nil { reason = .localRemoval }
    else { reason = .modified }
    return .init(config: config, id: id, code: task?.code ?? "T-\(id)", local: current, record: record, links: task?.links ?? [], peer: peer,
                 matches: record?.intent?.phase == .creating ? unassigned : nil, reason: reason,
                 otherMatches: record?.intent?.phase == .creating ? possible.filter { $0.id != id } : [])
  }

  func reviews(for work: [Work]) throws -> [Review] {
    let byID = Dictionary(work.map { ($0.id, $0) }, uniquingKeysWith: { a,_ in a })
    guard byID.count == work.count else { throw ConstanceProblem.invalid }
    let ids = Set(byID.keys).union(records.keys)
    let possible = possibleMatches(byID)
    return try ids.sorted().compactMap { try review($0, local: byID[$0], possible: possible) }.sorted { lhs,rhs in
      (lhs.reason == .new ? 1 : 0) < (rhs.reason == .new ? 1 : 0)
    }
  }

  mutating func approve(_ preview: Review, work: [Work]) throws {
    guard active, try review(preview.id, work: work) == preview,
          preview.record?.intent == nil,
          preview.local != nil || preview.record?.remote != nil else { throw ConstanceProblem.changed }
    if let desired = preview.local {
      guard config.mapping.outbound[desired.stage] != nil else { throw ConstanceProblem.mapping }
    }
    var record = preview.record ?? Record()
    // Keep the old ID until a new creation is visibly acknowledged. The
    // original row may return between approving a restore and reconnecting.
    record.intent = Intent(wanted: preview.local, expected: record.remote)
    if let marker = record.unconfirmedMarker, record.remote == nil {
      // Recognise a late receipt on the next read before any new POST.
      record.intent?.id = marker
      record.unconfirmedMarker = nil
      record.unconfirmedReceipt = nil
      record.stoppedBeforePost = nil
    }
    records[preview.id] = record
  }

  mutating func merge(_ board: ConstanceBoard, work: inout [Work], high: inout Int, now: Date) throws {
    try board.validate(config.environment.id)
    try config.mapping.check(board.columns)
    guard active, Set(work.map(\.id)).count == work.count else { throw ConstanceProblem.changed }
    let byID = Dictionary(uniqueKeysWithValues: board.tasks.map { ($0.id, $0) })
    let byMarker = Dictionary(uniqueKeysWithValues: board.tasks.compactMap { item in item.metadata.marker.map { ($0, item) } })
    let local = Dictionary(uniqueKeysWithValues: work.indices.map { (work[$0].id, $0) })
    let boundIDs = Set(records.values.compactMap(\.remoteID))
    var associated = Set<UUID>()
    var next = records
    for (id, var item) in records {
      let localOnly = ignored.contains(id) && local[id] != nil
      let current = localOnly ? nil : try local[id].map { try work[$0].constanceFields() }
      var peer = item.remoteID.flatMap { byID[$0] }
      let marker = item.intent?.expected == nil ? item.intent?.id ?? item.unconfirmedMarker : nil
      if let marker, let ack = byMarker[marker] {
        // A collaborator may remove the marker, then restore it after
        // this card has already been imported by its immutable server ID.
        // Only retire a deleted and excluded tombstone. Never discard a
        // live edit, a pending approval or a conflicting pair of peers.
        if ignored.contains(id), local[id] == nil, item.intent == nil,
           item.unconfirmedMarker == marker, peer == nil, boundIDs.contains(ack.id) {
          next[id] = nil
          ignored.remove(id)
          continue
        }
        guard peer == nil || peer?.id == ack.id else { throw ConstanceProblem.duplicate }
        item.unconfirmedMarker = nil
        item.unconfirmedReceipt = nil
        item.stoppedBeforePost = nil
        if !localOnly { ignored.remove(id) }
        peer = ack
        item.remoteID = ack.id
      }
      if let peer, item.unconfirmedReceipt == peer.id {
        item.unconfirmedReceipt = nil
        item.unconfirmedMarker = nil
        item.stoppedBeforePost = nil
      }
      if let peer, !associated.insert(peer.id).inserted { throw ConstanceProblem.duplicate }
      item.remote = peer
      if localOnly {
        // Recognise a late acknowledgement without opting the task back in
        // or applying a remote edit to a deliberately local copy.
        next[id] = item
        continue
      }
      let value = try peer?.value(config.mapping)
      if let intent = item.intent {
        if intent.wanted == value && (peer != nil || intent.phase == .deleting) {
          item.conflicted = nil
          // A lost acknowledgment. A later local edit remains a new change.
          item.base = value
          item.intent = nil
          if value == nil {
            next[id] = nil
            continue
          }
        } else if intent.phase == .creating && peer == nil {
          // No idempotency guarantee on the server. A socket error after
          // POST can never be repaired by automatically issuing another POST.
          next[id] = item
          continue
        } else if intent.phase == .editing, let peer, var edited = intent.wanted,
                  let prior = intent.expected, let stage = config.mapping.inbound[prior.columnId],
                  peer.id == prior.id, peer.columnId == prior.columnId {
          edited.stage = stage
          if value == edited && current == intent.wanted {
            item.intent?.phase = .queued
            item.intent?.expected = peer
          } else if current != intent.wanted || peer != prior {
            item.intent = nil
            if peer != prior && current != value { item.conflicted = true }
          }
          else { item.intent?.phase = .queued }
        } else if current != intent.wanted || peer != intent.expected {
          if peer != intent.expected && current != value { item.conflicted = true }
          item.intent = nil
        } else {
          item.intent?.phase = .queued
        }
      }

      if item.intent == nil {
        if value == nil && current == nil && item.unconfirmedMarker == nil { next[id] = nil; continue }
        if current == value {
          item.conflicted = nil
          item.base = value
        } else if item.conflicted != true, current == item.base, let value, let index = local[id] {
          value.apply(to: &work[index])
          item.base = value
        }
      }
      next[id] = item
    }

    // A second client may hold the original queued snapshot after a
    // successful POST. If a new remote row lost its marker, neither retrying
    // the POST nor guessing from its title is safe. Ask before associating it.
    let anonymous = board.tasks.filter { !associated.contains($0.id) && $0.metadata.marker == nil }
    unassigned = nil
    if !anonymous.isEmpty {
      for (id, row) in next {
        // A read while excluded must not turn a lost reply into a second
        // local task before the user can resume and identify it.
        if mayClaim(row, id: id, present: local[id] != nil) { unassigned = anonymous }
        guard let intent = row.intent, intent.expected == nil, intent.wanted != nil,
              intent.receipt == nil, row.remote == nil else { continue }
        if intent.phase == .queued { next[id]?.intent?.heldBeforePost = true }
        next[id]?.intent?.phase = .creating
        unassigned = anonymous
      }
    }
    let incoming = board.tasks.filter { !associated.contains($0.id) && (unassigned == nil || $0.metadata.marker != nil) }
    records = next
    try importCards(incoming, work: &work, high: &high)
    columns = board.columns.sorted { $0.position < $1.position }
    refreshed = now
  }

  /// Keep candidates aside while another unresolved POST could claim them.
  /// Once the last match is resolved the rest belong to this same snapshot.
  mutating func settleMatches(work: inout [Work], high: inout Int) throws {
    guard let cards = unassigned else { return }
    let present = Set(work.map(\.id))
    if !cards.isEmpty && records.contains(where: { mayClaim($0.value, id: $0.key, present: present.contains($0.key)) }) { return }
    try importCards(cards, work: &work, high: &high)
    unassigned = nil
  }

  mutating func importSeparately(_ card: ConstanceCard, work: inout [Work], high: inout Int) throws {
    guard let index = unassigned?.firstIndex(of: card) else { throw ConstanceProblem.changed }
    try importCards([card], work: &work, high: &high)
    unassigned?.remove(at: index)
    if unassigned?.isEmpty == true { unassigned = nil }
  }

  private mutating func importCards(_ cards: [ConstanceCard], work: inout [Work], high: inout Int) throws {
    var number = max(high, work.map(\.id).max() ?? 0, records.keys.max() ?? 0)
    var known = Set(records.values.compactMap(\.remoteID))
    for remote in cards {
      guard number < Int.max, known.insert(remote.id).inserted else { throw ConstanceProblem.invalid }
      number += 1
      let value = try remote.value(config.mapping)
      var task = Work(id: number, name: value.title, prefix: "T")
      value.apply(to: &task)
      work.append(task)
      records[number] = Record(remoteID: remote.id, base: value, remote: remote)
    }
    high = number
  }
}
