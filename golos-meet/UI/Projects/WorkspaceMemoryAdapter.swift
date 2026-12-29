import Foundation
import WorkspaceKit

extension WorkspaceKnowledgeAdapter {
    /// Consult the same revision and ancestry checks as the panel. A stale
    /// or contradictory statement is never a shortcut around source checks.
    nonisolated func overview(_ project: UUID) async throws -> WorkspaceMemory.Snapshot {
        let stamp = try await store.memoryPanelStamp()
        let page = try await journal.heads(projectID: project, limit: 50)
        var candidates = [(MemoryEvent, WorkspaceMemory.Fact)]()
        var conflicts = [WorkspaceMemory.Conflict]()
        var corrected = Set<String>()
        var withdrawn = Set<WorkspaceMemory.WithdrawnSource>()
        var meetingEvidence = [String: [KnowledgeChunk]]()
        var omitted = false
        for head in page.heads {
            try Task.checkCancellation()
            let event = head.entry.event
            if event.action == .retraction || (event.origin == .manual && !event.parentEventIDs.isEmpty) {
                // Keep the location, never the statement or a copy of the withdrawn text.
                // A project question must not re-promote this evidence via raw search.
                let evidence = event.sources.filter { event.evidenceChunkIDs.contains($0.chunk.id) }
                if evidence.isEmpty || evidence.count != event.evidenceChunkIDs.count { omitted = true }
                for ref in evidence where ref.ownerProjectIDs.contains(project) {
                    corrected.insert(event.statement.kind.rawValue + "/" + ref.identity)
                    switch ref.key.kind {
                    case .document:
                        guard let file = ref.document else { omitted = true; continue }
                        withdrawn.insert(.document(id: ref.key.chunkSourceID, version: file.versionID,
                                                   fragment: ref.chunk.id))
                    case .meeting:
                        meetingEvidence[ref.key.externalID, default: []].append(ref.chunk)
                    }
                }
                if event.action == .retraction { continue }
            }
            guard event.projectID == project, event.action == .assertion,
                  head.entry.evidenceState == .current, head.entry.supersededBy.isEmpty,
                  try await store.memoryPanelAncestryState(event.id) == .current,
                  let primary = try memoryFact(head.entry, project: project) else {
                omitted = true
                continue
            }
            if head.conflictingEventIDs.isEmpty {
                candidates.append((event, primary))
            } else {
                for peerID in head.conflictingEventIDs.prefix(4) {
                    try Task.checkCancellation()
                    guard let peer = try await journal.conflictPeer(peerID, of: event),
                          let secondary = try memoryFact(peer, project: project) else { omitted = true; continue }
                    conflicts.append(.init(primary, secondary))
                }
                if head.conflictingEventIDs.count > 4 { omitted = true }
            }
        }
        // Resolve once per meeting, with current ownership. If the original
        // bytes are gone we cannot safely use a raw fallback for this question.
        if !meetingEvidence.isEmpty {
            let access = try await store.snapshot().meetingProjects
            for (id, chunks) in meetingEvidence {
                try Task.checkCancellation()
                guard access[id]?.contains(project) == true,
                      let located = try? await transcripts.readLocated(meetingID: id) else {
                    omitted = true
                    continue
                }
                var seen = Set<Int>()
                for chunk in chunks {
                    guard let index = located.line(for: chunk) else { omitted = true; continue }
                    guard seen.insert(index).inserted else { continue }
                    let line = located.lines[index]
                    withdrawn.insert(.recording(id: id, start: line.location.startSeconds,
                                                digest: WorkspaceMemory.lineDigest(line.text)))
                }
            }
        }
        guard stamp == (try await store.memoryPanelStamp()) else { throw ProjectMemoryError.stale }
        // A later model run may choose a different subject for the same
        // corrected evidence. A different slot cannot restore a revoked quote.
        let facts = candidates.compactMap { event, fact -> WorkspaceMemory.Fact? in
            if event.origin == .model && event.sources.contains(where: {
                event.evidenceChunkIDs.contains($0.chunk.id) && corrected.contains(event.statement.kind.rawValue + "/" + $0.identity)
            }) { return nil }
            return fact
        }
        return .init(current: facts, omitted: omitted, limited: page.limited, withdrawn: withdrawn,
                     conflicts: conflicts, revision: stamp)
    }

    nonisolated private func memoryFact(_ entry: MemoryHistoryEntry, project: UUID) throws -> WorkspaceMemory.Fact? {
        let event = entry.event
        guard let kind = WorkspaceMemory.Kind(rawValue: event.statement.kind.rawValue) else { return nil }
        let evidence = event.sources.filter { event.evidenceChunkIDs.contains($0.chunk.id) }
        guard !evidence.isEmpty, evidence.count == event.evidenceChunkIDs.count,
              evidence.allSatisfy({ $0.ownerProjectIDs.contains(project) }) else {
            return nil
        }
        let links = try evidence.map { source -> WorkspaceMatch in
            let origin: WorkspaceMatch.Source
            switch source.key.kind {
            case .document:
                guard let file = source.document else { throw ProjectMemoryError.stale }
                origin = .document(.init(id: source.key.chunkSourceID, version: file.versionID,
                                         title: source.title, filename: file.originalName))
            case .meeting:
                origin = .recording(id: source.key.externalID, start: source.chunk.location.startSeconds)
            }
            return WorkspaceMatch(source: origin, passage: Self.passage(source.chunk), semantic: false, ownerID: project,
                                  transcriptRevision: source.key.kind == .meeting ? WorkspaceMemory.lineDigest(source.fileStamp) : nil)
        }
        let day = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: "ru_RU"),
                                   timeZone: TimeZone(secondsFromGMT: 0)!)
        var qualifiers = event.statement.conditions.sorted { $0.key < $1.key }.map { $0.key + " — " + $0.value }
        if let date = event.decisionDate { qualifiers.append("решение от " + date.formatted(day)) }
        if let range = event.statement.deadline {
            let a = range.earliest.formatted(day), b = range.latest.formatted(day)
            qualifiers.append(a == b ? a : a + " – " + b)
        }
        return .init(kind: kind, text: event.statement.text, sources: links,
                     manual: event.origin == .manual, qualifications: qualifiers,
                     participants: event.participants ?? [], version: entry.sequence, recordedAt: event.extractedAt)
    }
}

extension WorkspaceKnowledgeAdapter {
    /// The route is a locator only, never proof that a source still belongs
    /// to this project. Even an offline note needs the exact bytes on both
    /// sides of the user's preview.
    nonisolated func prepareNote(_ project: UUID, source: WorkspaceMemory.Source) async throws -> WorkspaceMemory.Preview {
        let ownership = try await store.noteOwnershipEpoch()
        let scope = KnowledgeSearchScope.project(project)
        let chunk: KnowledgeChunk
        let key: EmbeddingSourceKey
        var fragments: [String] = []
        switch source {
        case let .document(document, fragment):
            let available = try await store.knowledgeSearchCatalog(scope: scope)
            guard let item = available.sources.first(where: {
                $0.document?.id == document.version && $0.document?.documentID == document.id && $0.owners.contains(project)
            }), let exact = try await store.chunks(for: document.version).first(where: { $0.id == fragment }) else {
                throw KnowledgeSearchError.sourceChanged
            }
            key = item.key
            chunk = exact
        case let .recording(id, start, digest, fragment):
            guard start.isFinite, start >= 0, !digest.isEmpty,
                  try await store.snapshot().meetingProjects[id]?.contains(project) == true else {
                throw KnowledgeSearchError.scopeUnavailable
            }
            key = EmbeddingSourceKey(kind: .meeting, externalID: id)
            let observed = try await store.observeEmbeddingSource(key)
            let located = try await transcripts.readLocated(meetingID: id)
            let snapshot = located.snapshot
            let candidates = located.lines.indices.filter { index in
                let line = located.lines[index]
                guard let time = line.location.startSeconds, abs(time - start) < 0.0001 else { return false }
                return WorkspaceMemory.lineDigest(line.text) == digest
            }
            guard candidates.count == 1, let index = candidates.first else { throw KnowledgeSearchError.sourceChanged }
            let parts = snapshot.chunks.filter { located.lineIndices[$0.ordinal] == index }
            if let fragment {
                guard let exact = parts.first(where: { $0.id == fragment }) else { throw KnowledgeSearchError.sourceChanged }
                chunk = exact
            } else {
                guard let first = parts.first else { throw KnowledgeSearchError.sourceChanged }
                chunk = first
                if parts.count > 1 { fragments = parts.map(\.id) }
            }
            // A ready transcript may arrive before the local indexing worker.
            // Register just that verified transcript, with no model download.
            if observed.revision != snapshot.revision {
                guard try await store.noteOwnershipEpoch() == ownership,
                      try await store.synchronizeMeetingEmbedding(snapshot, replacing: observed) else {
                    throw KnowledgeSearchError.sourceChanged
                }
            }
        }
        try Task.checkCancellation()
        let catalogue = try await store.knowledgeSearchCatalog(scope: scope)
        guard var entry = catalogue.sources.first(where: { $0.key == key && $0.owners.contains(project) }) else {
            throw KnowledgeSearchError.scopeUnavailable
        }
        entry.title = await reader.title(entry)
        let stamp = try await reader.identity(entry)
        let hit = KnowledgeSearchHit(source: entry, chunk: chunk, model: catalogue.model, scope: scope,
                                     matchedWords: false, matchedMeaning: false, fileStamp: stamp)
        try await store.validateKnowledgeSearchHit(hit)
        _ = try await reader.read(hit, includePDF: false)
        try await store.validateKnowledgeSearchHit(hit)
        guard try await store.noteOwnershipEpoch() == ownership else { throw ProjectMemoryError.stale }
        return .init(text: chunk.text, location: KnowledgeSearchLocation.label(chunk), fragments: fragments) { [journal, reader] kind, text in
            guard let category = MemoryFactKind(rawValue: kind.rawValue) else { throw ProjectMemoryError.invalid }
            try Task.checkCancellation()
            _ = try await reader.read(hit, includePDF: false)
            let publication = try await journal.saveNote(projectID: project, hit: hit, ownership: ownership,
                                                         kind: category, text: text)
            switch publication {
            case .inserted: return .saved
            case .unchanged: return .alreadyInHistory
            }
        }
    }
}
