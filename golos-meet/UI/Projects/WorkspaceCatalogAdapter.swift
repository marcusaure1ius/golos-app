import Foundation
import WorkspaceKit

extension ProjectLibrary {
    var workspaceCatalog: WorkspaceCatalog {
        WorkspaceCatalog { [self] action in
            switch action {
            case let .create(id, name):
                _ = try await create(name: name, parentID: nil, id: id)
            case let .rename(id, name):
                try await rename(id: id, name: name)
            case let .remove(id):
                try await removeEmpty(id: id)
            }
            return workspaceProjects
        }
    }

    var workspaceProjects: [WorkspaceProject] {
        projects.map { WorkspaceProject(id: $0.id, name: path(for: $0.id), localName: $0.name, parentID: $0.parentID) }
    }
}
