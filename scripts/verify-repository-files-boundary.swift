import Foundation
@testable import RepoDesk

@MainActor private final class BoundaryWindowStore: WindowStateStoring {
    func state(for workspaceURL: URL) -> WorkspaceWindowState { .initial }
    func save(_ state: WorkspaceWindowState, for workspaceURL: URL) {}
}

private struct BoundaryError: Error, CustomStringConvertible { let description: String }

@main @MainActor enum VerifyRepositoryFilesBoundary {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-FilesBoundary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("group/child", isDirectory: true)
        let unregistered = root.appendingPathComponent("unregistered")
        let worktree = root.appendingPathComponent("worktree")
        for dir in [root.appendingPathComponent(".git"), child.appendingPathComponent(".git"),
                    unregistered.appendingPathComponent(".git"), worktree, root.appendingPathComponent("module")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("gitdir: /tmp/nonexistent-worktree-metadata".utf8).write(to: worktree.appendingPathComponent(".git"))
        for dir in [root, child, unregistered, worktree, root.appendingPathComponent("module")] {
            try Data("boundaryNeedle".utf8).write(to: dir.appendingPathComponent("Needle.txt"))
        }
        let parent = RegisteredRepository(displayName: "parent", relativePath: ".", isPinned: false)
        let nested = RegisteredRepository(displayName: "child", relativePath: "group/child", isPinned: false)
        let defaults = UserDefaults(suiteName: "RepoDesk.Boundary.\(UUID().uuidString)")!
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: [parent, nested],
                             selectedRepositoryID: parent.id, selectedSection: .files,
                             repositoryStore: UserDefaultsRepositoryStore(defaults: defaults),
                             windowStateStore: BoundaryWindowStore(),
                             appPreferencesStore: UserDefaultsAppPreferencesStore(defaults: defaults),
                             restoresWorkspaceOnLaunch: false)
        state.selectRepositoryContext(parent.id)
        await state.loadDirectory(root)
        // In-flight context restoration may already be loading this same directory.
        for _ in 0..<200 where state.loadingDirectoryURLs.contains(root) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let names = Set((state.fileChildren[root] ?? []).map(\.name))
        guard !names.contains("unregistered"), !names.contains("worktree"), names.contains("module") else {
            throw BoundaryError(description: "Parent Files retained nested Git repositories: \(names.sorted())")
        }
        await state.loadDirectory(root.appendingPathComponent("group", isDirectory: true))
        guard !(state.fileChildren[root.appendingPathComponent("group", isDirectory: true)] ?? []).contains(where: { $0.name == "child" }) else {
            throw BoundaryError(description: "Nested repository under a normal grouping directory remained visible")
        }
        await state.loadDirectory(child)
        guard state.fileChildren[child] == nil else { throw BoundaryError(description: "Parent context cached a hidden child tree") }
        state.searchFiles(query: "Needle")
        try await wait { !state.isSearchingFiles }
        guard state.fileSearchResults.count == 2 else { throw BoundaryError(description: "Parent filename search crossed a repository boundary") }
        state.searchWorkspaceText(query: "boundaryNeedle")
        try await wait { !state.isSearchingText }
        guard state.textSearchResults.count == 2 else { throw BoundaryError(description: "Parent text search crossed a repository boundary") }
        state.selectRepositoryContext(nested.id)
        await state.loadDirectory(child)
        try await wait { !state.loadingDirectoryURLs.contains(child) }
        guard state.fileChildren[child]?.contains(where: { $0.name == "Needle.txt" }) == true else {
            throw BoundaryError(description: "Selecting a child repository did not restore normal browsing")
        }
        state.selectWorkspaceContext()
        state.searchFiles(query: "Needle")
        try await wait { !state.isSearchingFiles }
        guard state.fileSearchResults.count == 5 else { throw BoundaryError(description: "Workspace filename search lost cross-repository results") }
        state.searchWorkspaceText(query: "boundaryNeedle")
        try await wait { !state.isSearchingText }
        guard state.textSearchResults.count == 5 else { throw BoundaryError(description: "Workspace text search lost cross-repository results") }
        print("Repository Files/search boundaries passed (registered, unregistered, worktree, grouped, workspace)")
    }

    private static func wait(_ condition: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !condition() {
            guard start.duration(to: .now) < .seconds(5) else { throw BoundaryError(description: "Boundary verification timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
