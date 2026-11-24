import Foundation
@testable import RepoDesk

private struct VerificationFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
@main
enum VerifyHistoryMergeFilter {
    static func main() async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoDeskMergeFilter-\(UUID().uuidString)", isDirectory: true)
        let repositoryURL = workspace.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let suiteName = "RepoDeskMergeFilter.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsWindowStateStore(defaults: defaults)

        _ = try await git(["init", "-b", "main"], at: repositoryURL)
        _ = try await git(["config", "user.name", "Filter Author"], at: repositoryURL)
        _ = try await git(["config", "user.email", "filter@example.invalid"], at: repositoryURL)
        try Data("tracked\n".utf8).write(to: repositoryURL.appendingPathComponent("old.txt"))
        _ = try await git(["add", "old.txt"], at: repositoryURL)
        _ = try await git(["commit", "-m", "Initial"], at: repositoryURL)
        let root = try await git(["rev-parse", "HEAD"], at: repositoryURL)
        _ = try await git(["mv", "old.txt", "renamed.txt"], at: repositoryURL)
        _ = try await git(["commit", "-m", "Rename"], at: repositoryURL)
        let tree = try await git(["rev-parse", "HEAD^{tree}"], at: repositoryURL)
        let side = try await git(["-c", "user.name=Side Author", "commit-tree", tree, "-p", root, "-m", "Side"], at: repositoryURL)
        let other = try await git(["commit-tree", tree, "-p", root, "-m", "Other side"], at: repositoryURL)
        _ = try await git(["update-ref", "refs/heads/side", side], at: repositoryURL)
        var head = try await git(["rev-parse", "HEAD"], at: repositoryURL)
        var ordinaryWithMergeTitle = ""
        for index in 0..<55 {
            head = try await git(["commit-tree", tree, "-p", head, "-m", index == 0 ? "Merge branch 'title-only'" : "Change \(index)"], at: repositoryURL)
            if index == 0 { ordinaryWithMergeTitle = head }
            head = try await git(["commit-tree", tree, "-p", head, "-p", side, "-m", "同步变更 \(index)"], at: repositoryURL)
        }
        head = try await git(["commit-tree", tree, "-p", head, "-p", side, "-p", other, "-m", "Three parents"], at: repositoryURL)
        _ = try await git(["update-ref", "refs/heads/main", head], at: repositoryURL)

        let reader = SystemGitRepositoryReader()
        func history(hidden: Bool, limit: Int = 500, skip: Int = 0, path: String? = nil,
                     hash: String? = nil, revision: String? = nil, author: String? = nil) async throws -> [GitCommitSummary] {
            try await reader.history(repositoryURL: repositoryURL, path: path, hashPrefix: hash,
                                     limit: limit, skip: skip, revision: revision, author: author,
                                     excludingMerges: hidden)
        }
        let all = try await history(hidden: false)
        let expected = all.filter { !$0.isMerge }
        let filtered = try await history(hidden: true)
        try require(all.first?.parentHashes.count == 3, "Fixture must include an octopus merge")
        try require(filtered == expected && filtered.contains { $0.hash == ordinaryWithMergeTitle },
                    "Filter must use parent count and preserve normal commits and order, regardless of title")
        let first = try await history(hidden: true, limit: 50)
        let second = try await history(hidden: true, limit: 50, skip: 50)
        try require(first.count == 50 && first + second == expected, "Pagination must count visible commits without gaps or duplicates")
        try require(try await history(hidden: true, hash: head).isEmpty, "Hash search must respect the merge filter")
        try require(try await history(hidden: false, hash: head).map(\.hash) == [head], "Disabling filtering must reveal an exact merge hash")
        try require(try await history(hidden: true, hash: ordinaryWithMergeTitle).map(\.hash) == [ordinaryWithMergeTitle], "Normal hash search must still work")
        try require(try await history(hidden: true, revision: "side", author: "Side Author").map(\.hash) == [side], "Branch and author filters must compose")
        try require(try await history(hidden: true, revision: "side", author: "Filter Author").map(\.hash) == [root], "Author scope must retain matching ancestors and exclude other authors")
        let fileHistory = try await history(hidden: true, path: "renamed.txt")
        try require(fileHistory.contains { $0.hash == root } && fileHistory.allSatisfy { !$0.isMerge }, "File filtering must follow renames")
        try require(try await history(hidden: true, path: "renamed.txt", hash: root).map(\.hash) == [root], "File hash search must follow renames")

        let repository = RegisteredRepository(displayName: "repo", relativePath: "repo", isPinned: false)
        let otherRepository = RegisteredRepository(displayName: "other", relativePath: "other", isPinned: false)
        let state = AppState(workspace: WorkspaceSummary(url: workspace), repositories: [repository, otherRepository],
                             selectedRepositoryID: repository.id, selectedSection: .history,
                             gitRepositoryReader: reader, windowStateStore: store, restoresWorkspaceOnLaunch: false)
        try require(!state.historyHidesMergeCommits, "A new repository must show merges by default")
        await state.loadHistory()
        try await waitUntil { !state.isLoadingCommit }
        try require(state.selectedCommitHash == head, "Fixture must select a merge before toggling")
        state.setHistoryHidesMergeCommits(true)
        try await waitUntil { !state.isLoadingHistory && !state.isLoadingCommit }
        try require(state.commitHistory == first && state.hasMoreHistory && state.selectedCommitDetail?.summary.isMerge == false,
                    "Toggling must reload visible rows and replace hidden selection and detail")
        await state.loadHistory(reset: false)
        try require(state.commitHistory == expected && !state.hasMoreHistory, "AppState load-more must use filtered offsets")
        state.setHistoryHashQuery(head)
        try await waitUntil { !state.isLoadingHistory }
        try require(state.commitHistory.isEmpty && state.selectedCommitHash == nil && state.selectedCommitDetail == nil,
                    "An excluded exact hash must clear stale selection and detail")
        state.setHistoryHidesMergeCommits(false)
        try await waitUntil { !state.isLoadingHistory && !state.isLoadingCommit }
        try require(state.commitHistory.map(\.hash) == [head], "Toggling off must retain the hash query and reveal the merge")
        state.setHistoryHashQuery("")
        state.setHistoryHidesMergeCommits(true)
        try await waitUntil { !state.isLoadingHistory }
        state.selectRepository(otherRepository.id)
        try require(!state.historyHidesMergeCommits, "A second repository must not inherit the first repository's setting")
        state.selectRepository(repository.id)
        try require(state.historyHidesMergeCommits, "Returning to a repository must restore its own setting")
        state.selectRepositoryContext(repository.id)
        state.persistStateBeforeTermination()
        let persisted = store.state(for: workspace)
        try require(persisted.historyHidesMergeCommitsByRepository == [repository.id: true], "Repository filter must be persisted")
        try require(try JSONDecoder().decode(WorkspaceWindowState.self, from: JSONEncoder().encode(persisted)) == persisted,
                    "Extended state must round-trip")
        let legacy = try JSONDecoder().decode(WorkspaceWindowState.self, from: Data("{}".utf8))
        try require(legacy.historyHidesMergeCommitsByRepository.isEmpty, "Existing saved state must default to showing merges")
        let restored = AppState(workspaceStore: RestoringWorkspaceStore(url: workspace),
                                repositoryStore: RestoringRepositoryStore(repositories: [repository, otherRepository], selectedID: repository.id),
                                gitRepositoryReader: reader, windowStateStore: store)
        try require(restored.historyHidesMergeCommits, "App restart must restore the active repository filter")
        restored.removeRepository(repository.id)
        try require(restored.selectedRepositoryID == otherRepository.id && !restored.historyHidesMergeCommits,
                    "Removing the active repository must use the replacement repository's own setting")

        // Hold an unfiltered response until after a newer filtered request has finished.
        let gate = SuspendedHistoryRunner()
        let racingState = AppState(workspace: WorkspaceSummary(url: workspace), repositories: [repository],
                                   selectedRepositoryID: repository.id, gitRepositoryReader: SystemGitRepositoryReader(commandRunner: gate),
                                   windowStateStore: store, restoresWorkspaceOnLaunch: false)
        let oldLoad = Task { await racingState.loadHistory() }
        try await waitUntil { await gate.started }
        racingState.setHistoryHidesMergeCommits(true)
        try await waitUntil { !racingState.isLoadingHistory }
        await gate.release()
        await oldLoad.value
        try require(racingState.commitHistory == first, "An old unfiltered response must not overwrite a newer filtered page")
        print("History merge filter verification passed (parent count, octopus, pagination, scopes, hash/file search, selection, repository persistence, restart, stale requests)")
    }

    private static func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw VerificationFailure(message: "Timed out waiting for History")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw VerificationFailure(message: message) }
    }

    private static func git(_ arguments: [String], at repositoryURL: URL) async throws -> String {
        let result = try await SystemCommandRunner().run(CommandRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments,
            workingDirectoryURL: repositoryURL, environment: nil
        ))
        guard result.terminationStatus == 0 else {
            throw VerificationFailure(message: String(decoding: result.standardError, as: UTF8.self))
        }
        return String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
private final class RestoringWorkspaceStore: WorkspaceStoring {
    let url: URL
    init(url: URL) { self.url = url }
    func restoreLastWorkspace() -> URL? { url }
    func recentWorkspaces() -> [RecentWorkspace] { [] }
    func rememberWorkspace(_ url: URL) {}
    func removeWorkspace(_ workspace: RecentWorkspace) {}
    func resolve(_ workspace: RecentWorkspace) -> URL { url }
}

@MainActor
private final class RestoringRepositoryStore: RepositoryStoring {
    let repositories: [RegisteredRepository]
    let selectedID: String
    init(repositories: [RegisteredRepository], selectedID: String) {
        self.repositories = repositories
        self.selectedID = selectedID
    }
    func state(for workspaceURL: URL) -> RepositoryWorkspaceState {
        RepositoryWorkspaceState(repositories: repositories, selectedRepositoryID: selectedID)
    }
    func save(_ state: RepositoryWorkspaceState, for workspaceURL: URL) {}
}

private actor SuspendedHistoryRunner: CommandRunning {
    private(set) var started = false
    private var continuation: CheckedContinuation<Void, Never>?
    func run(_ request: CommandRequest) async throws -> CommandResult {
        let result = try await SystemCommandRunner().run(request)
        if request.arguments.first == "log", request.arguments.contains(where: { $0.hasPrefix("--max-count=") }),
           !request.arguments.contains("--no-merges"), !started {
            started = true
            await withCheckedContinuation { continuation = $0 }
        }
        return result
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}
