import Foundation
import Testing
@testable import golos_meet
import WorkspaceKit

@MainActor
@Suite struct UnifiedProjectTests {
    @Test func hierarchyPolicyAndOwnershipSurviveRenameAndDeletionIsGuarded() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("knowledge.sqlite")
        let library = ProjectLibrary(store: ProjectStore(url: url))
        await library.reload()
        let id = UUID()
        let a = try await library.create(name: "Тест", parentID: nil, id: id)
        let b = try await library.create(name: "Тест", parentID: a.id)
        #expect(a.id == id)
        #expect(a.cloudPolicy == .localOnly)
        try await library.setCloudPolicy(.askEveryTime, for: id)
        try await library.assign(meetingID: "only-b", projectIDs: [b.id])
        try await library.rename(id: id, name: "   Родитель ")
        #expect(library.workspaceProjects.first { $0.id == b.id }?.name == "Родитель / Тест")
        #expect(library.workspaceProjects.first { $0.id == b.id }?.localName == "Тест")
        await #expect(throws: ProjectStoreError.invalidName) { try await library.rename(id: id, name: String(repeating: "я", count: 201)) }
        await #expect(throws: ProjectStoreError.notEmpty) { try await library.removeEmpty(id: id) }
        await #expect(throws: ProjectStoreError.notEmpty) { try await library.removeEmpty(id: b.id) }
        let reopened = ProjectStore(url: url)
        let state = try await reopened.snapshot()
        #expect(state.meetingProjects["only-b"] == [b.id])
        #expect(state.projects.first { $0.id == id }?.name == "Родитель")
        #expect(state.projects.first { $0.id == id }?.cloudPolicy == .askEveryTime)
        try await library.assign(meetingID: "only-b", projectIDs: [])
        try await library.removeEmpty(id: b.id)
        try await library.removeEmpty(id: id)
        #expect(try await reopened.snapshot().projects.isEmpty)
    }

    @Test func duplicateUUIDFailsClosedAndDoesNotAdoptExistingPolicy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProjectStore(url: dir.appendingPathComponent("knowledge.sqlite"))
        let original = try await store.createProject(name: "Первый")
        try await store.setCloudPolicy(.allowSelectedContext, for: original.id)
        await #expect(throws: (any Error).self) { _ = try await store.createProject(name: "Второй", id: original.id) }
        let next = try await store.createProject(name: "Первый")
        #expect(next.id != original.id)
        #expect(next.cloudPolicy == .localOnly)
        let state = try await store.snapshot()
        #expect(state.projects.count == 2)
        #expect(state.projects.first { $0.id == original.id }?.name == "Первый")
    }
}
