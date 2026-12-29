import Foundation
import CryptoKit

/// Scope of the material behind a card. An approval is for this board, this
/// projection, these revisions and these owners, never for future changes.
struct ConstanceGrant: Equatable, Sendable {
  let owners: [String]
  let stamp: Data
  private let project: UUID
  private let id: Int
  private let links: [Attachment]
  fileprivate init(id: Int, project: UUID, links: [Attachment], access: WorkspaceAgentService.Access) throws {
    self.id = id
    self.project = project
    self.links = links
    let rows = access.owners.sorted { $0.id.uuidString < $1.id.uuidString }
    guard rows.contains(where: { $0.id == project }), !rows.contains(where: { $0.policy == .denied }) else {
      throw ConstanceProblem.restricted
    }
    owners = rows.map { $0.name + ($0.policy == .ask ? " · разовое согласие" : "") }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    var bytes = try encoder.encode(links)
    bytes.append(try encoder.encode([project.uuidString, String(id), access.revision] + rows.map { $0.id.uuidString } + owners))
    stamp = Data(SHA256.hash(data: bytes))
  }

  fileprivate func matches(_ owner: UUID, _ task: Int, _ sources: [Attachment]) -> Bool {
    project == owner && task == id && links == sources
  }
}

extension Model {
  /// A hand-written card without sources uses the explicit board permission.
  /// Derived text also requires all source owners' project policies.
  private func boardSources(_ id: Int) throws -> [Attachment]? {
    guard let root = work.first(where: { $0.id == id }) else { return nil }
    var pending = [root]
    var visited = Set<Int>()
    var links: [Attachment] = []
    var derived = false
    while let task = pending.popLast() {
      guard visited.insert(task.id).inserted else { continue }
      derived = derived || task.origin != nil || task.agentSignature != nil
      var references = task.provenance ?? []
      for link in task.links ?? [] where !references.contains(link) { references.append(link) }
      if let origin = task.origin, task.provenance == nil {
        // Older cards may have lost their visible links before this upgrade.
        if let chat = threads.lazy.compactMap({ $0.messages.first { $0.id == origin } }).first {
          for link in chat.citations + chat.files where !references.contains(link) { references.append(link) }
        } else if linked && references.isEmpty { throw ConstanceProblem.restricted }
      }
      for link in references {
        guard link.ownerID == nil || link.ownerID == uid, links.count < 100,
              link.fromIndex || link.document != nil || link.recordingID != nil ||
              link.taskID != nil || link.meetingID != nil else { throw ConstanceProblem.restricted }
        links.append(link)
        if let other = link.taskID {
          guard let parent = work.first(where: { $0.id == other }) else { throw ConstanceProblem.restricted }
          pending.append(parent)
        }
      }
    }
    guard canCite(links) else { throw ConstanceProblem.restricted }
    if !linked {
      guard !wasLinked, links.allSatisfy({ $0.agentSource == nil }) else { throw ConstanceProblem.restricted }
      return nil
    }
    return derived || !links.isEmpty ? links : nil
  }

  func boardGrant(_ id: Int) async throws -> ConstanceGrant? {
    guard let links = try boardSources(id) else { return nil }
    guard let service = knowledge?.agent else { throw ConstanceProblem.restricted }
    let project = uid
    let access: WorkspaceAgentService.Access
    do { access = try await service.authorize(project, Set(links.compactMap(\.agentSource))) }
    catch is CancellationError { throw CancellationError() }
    catch { throw ConstanceProblem.restricted }
    guard uid == project, try boardSources(id) == links else { throw ConstanceProblem.changed }
    return try ConstanceGrant(id: id, project: project, links: links, access: access)
  }

  func checkBoardGrant(_ grant: ConstanceGrant?, id: Int) throws {
    if let links = try boardSources(id) {
      guard grant?.matches(uid, id, links) == true else { throw ConstanceProblem.restricted }
    } else if grant != nil { throw ConstanceProblem.changed }
  }
}
