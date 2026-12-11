import Foundation
@testable import RepoDesk

private struct RefreshFailure: Error, CustomStringConvertible { let description: String }
private struct RefreshMonitor: WorkspaceChangeMonitoring {
    let stream: AsyncStream<WorkspaceChangeBatch>
    func events(in workspaceURL: URL) -> AsyncStream<WorkspaceChangeBatch> { stream }
}
private actor SlowRefreshLanguageProvider: JavaLanguageProviding {
    nonisolated let events = AsyncStream<JavaLanguageProviderEvent> { _ in }
    private(set) var notifications = 0
    func configure(_ settings: JavaIndexSettings) async {}
    func updateWorkspace(workspaceURL: URL?, repositories: [RegisteredRepository], projectJavaHome: String?,
                         mavenUserSettingsFile: String?, mavenLocalRepositoryURL: URL?) async {}
    func prioritize(repositoryID: RegisteredRepository.ID) async {}
    func navigationTargets(repositoryID: RegisteredRepository.ID, request: JavaNavigationRequest) async -> [JavaNavigationTarget] { [] }
    func searchSymbols(_ request: JavaSymbolSearchRequest) async -> [JavaNavigationTarget] { [] }
    func semanticTokens(repositoryID: RegisteredRepository.ID, fileURL: URL, text: String) async -> [JavaSemanticToken] { [] }
    func notifyFilesChanged(_ fileURLs: [URL]) async {
        notifications += 1
        try? await Task.sleep(for: .seconds(2))
    }
    func setBackgroundIndexingPaused(_ paused: Bool) async {}
    func rebuildIndex(repositoryID: RegisteredRepository.ID) async {}
    func clearUnusedCaches() async {}
    func shutdown() async {}
}
private actor RefreshCountingBrowser: WorkspaceFileBrowsing {
    private var reads: [String: Int] = [:]
    func children(of directoryURL: URL) async throws -> [WorkspaceFileEntry] {
        reads[directoryURL.standardizedFileURL.path, default: 0] += 1
        return try await FileSystemWorkspaceBrowser().children(of: directoryURL)
    }
    func count(_ url: URL) -> Int { reads[url.standardizedFileURL.path] ?? 0 }
}

@MainActor private final class RefreshWindowStore: WindowStateStoring {
    func state(for workspaceURL: URL) -> WorkspaceWindowState { .initial }
    func save(_ state: WorkspaceWindowState, for workspaceURL: URL) {}
}

@main @MainActor enum VerifyWorkspaceRefreshIsolation {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-Refresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.service", isDirectory: true)
        let b = root.appendingPathComponent("b.service", isDirectory: true)
        for url in [root, a, b] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["init", "--quiet", url.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RefreshFailure(description: "Could not initialize fixture repository") }
        }
        try Data("a.service/\nb.service/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        let repositories = [
            RegisteredRepository(displayName: "parent", relativePath: ".", isPinned: false),
            RegisteredRepository(displayName: "a", relativePath: "a.service", isPinned: false),
            RegisteredRepository(displayName: "b", relativePath: "b.service", isPinned: false)
        ]
        let ignoreReader = SystemGitRepositoryReader()
        let allIgnored = try await ignoreReader.includesAnyUnignoredPath(repositoryURL: root,
            paths: ["a.service/First.java", "a.service/tab\tname.java", "b.service/line\nname.java", "b.service/中文.java"])
        let mixedIgnored = try await ignoreReader.includesAnyUnignoredPath(repositoryURL: root,
            paths: ["a.service/First.java", "parent-owned.txt"])
        guard !allIgnored, mixedIgnored else { throw RefreshFailure(description: "Parent Git ignore checks dropped included changes") }
        let pair = AsyncStream<WorkspaceChangeBatch>.makeStream(bufferingPolicy: .unbounded)
        let provider = SlowRefreshLanguageProvider()
        let defaults = UserDefaults(suiteName: "RepoDesk.Refresh.\(UUID().uuidString)")!
        let logger = AppDiagnosticLogger(logURL: root.appendingPathComponent("refresh.log"))
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: repositories,
                             selectedRepositoryID: repositories[0].id, selectedSection: .files,
                             repositoryStore: UserDefaultsRepositoryStore(defaults: defaults),
                             gitRepositoryReader: SystemGitRepositoryReader(diagnosticLogger: logger),
                             workspaceChangeMonitor: RefreshMonitor(stream: pair.stream),
                             windowStateStore: RefreshWindowStore(),
                             appPreferencesStore: UserDefaultsAppPreferencesStore(defaults: defaults),
                             javaLanguageProvider: provider, diagnosticLogger: logger,
                             restoresWorkspaceOnLaunch: false)
        state.selectRepositoryContext(repositories[0].id)
        let monitoring = Task { await state.monitorWorkspace() }
        let first = a.appendingPathComponent("First.java")
        try Data("class First {}".utf8).write(to: first)
        let start = ContinuousClock.now
        pair.continuation.yield(WorkspaceChangeBatch(changedURLs: [first], requiresFullRescan: false, monitoringError: nil))
        while state.repositorySnapshots[repositories[1].id] == nil {
            guard start.duration(to: .now) < .seconds(1) else {
                throw RefreshFailure(description: "Git refresh waited for a two-second Java notification")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard state.repositorySnapshots[repositories[0].id] == nil else {
            throw RefreshFailure(description: "A child source change refreshed the parent repository")
        }
        print("Git refresh during slow Java notification: \(start.duration(to: .now))")
        for number in 0..<100 {
            let file = (number.isMultiple(of: 2) ? a : b).appendingPathComponent("Burst\(number).java")
            try Data("class Burst\(number) {}".utf8).write(to: file)
            pair.continuation.yield(WorkspaceChangeBatch(changedURLs: [file], requiresFullRescan: false, monitoringError: nil))
        }
        pair.continuation.finish()
        await monitoring.value
        let aChanges = state.repositorySnapshots[repositories[1].id]?.changes.count ?? 0
        let bChanges = state.repositorySnapshots[repositories[2].id]?.changes.count ?? 0
        guard aChanges == 51, bChanges == 50, state.repositorySnapshots[repositories[0].id] == nil else {
            throw RefreshFailure(description: "Burst coalescing lost changes or refreshed the wrong repository: a=\(aChanges), b=\(bChanges)")
        }
        let lines = try String(contentsOf: root.appendingPathComponent("refresh.log"), encoding: .utf8).components(separatedBy: "\n")
        let snapshots = lines.filter { $0.contains("git-snapshot end ") }.count
        guard snapshots <= 6 else { throw RefreshFailure(description: "100 events scheduled \(snapshots) full repository snapshots") }
        print("100 file events: \(snapshots) repository snapshots, all 101 changes retained")
        // Pangmaoyun tracks gitlinks without a .gitmodules file. Preserve its
        // aggregate Git status while keeping child contents out of parent Files.
        let commit = Process()
        commit.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        commit.arguments = ["-C", a.path, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                            "commit", "--allow-empty", "--quiet", "-m", "fixture"]
        try commit.run(); commit.waitUntilExit()
        guard commit.terminationStatus == 0 else { throw RefreshFailure(description: "Could not create child fixture commit") }
        let hashProcess = Process()
        let output = Pipe()
        hashProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        hashProcess.arguments = ["-C", a.path, "rev-parse", "HEAD"]
        hashProcess.standardOutput = output
        try hashProcess.run()
        let hash = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        hashProcess.waitUntilExit()
        let addLink = Process()
        addLink.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        addLink.arguments = ["-C", root.path, "update-index", "--add", "--cacheinfo", "160000,\(hash),a.service"]
        try addLink.run(); addLink.waitUntilExit()
        guard addLink.terminationStatus == 0 else { throw RefreshFailure(description: "Could not add fixture Gitlink") }
        let paths = try await SystemGitRepositoryReader(diagnosticLogger: logger).trackedGitlinkPaths(repositoryURL: root)
        guard paths == ["a.service"] else { throw RefreshFailure(description: "Gitlinks without .gitmodules were not detected") }
        let secondPair = AsyncStream<WorkspaceChangeBatch>.makeStream()
        let linkedBrowser = RefreshCountingBrowser()
        let linkedState = AppState(workspace: WorkspaceSummary(url: root), repositories: repositories,
            selectedRepositoryID: repositories[0].id, selectedSection: .files,
            repositoryStore: UserDefaultsRepositoryStore(defaults: defaults),
            gitRepositoryReader: SystemGitRepositoryReader(diagnosticLogger: logger),
            workspaceFileBrowser: linkedBrowser, workspaceChangeMonitor: RefreshMonitor(stream: secondPair.stream), windowStateStore: RefreshWindowStore(),
            appPreferencesStore: UserDefaultsAppPreferencesStore(defaults: defaults), javaLanguageProvider: provider,
            diagnosticLogger: logger, restoresWorkspaceOnLaunch: false)
        linkedState.selectRepositoryContext(repositories[0].id)
        await linkedState.loadDirectory(root)
        for _ in 0..<200 where linkedState.loadingDirectoryURLs.contains(root.standardizedFileURL) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let parentReads = await linkedBrowser.count(root)
        let linkedMonitoring = Task { await linkedState.monitorWorkspace() }
        secondPair.continuation.yield(WorkspaceChangeBatch(changedURLs: [first, a], requiresFullRescan: false, monitoringError: nil))
        secondPair.continuation.finish()
        await linkedMonitoring.value
        guard linkedState.repositorySnapshots[repositories[0].id] != nil,
              linkedState.repositorySnapshots[repositories[1].id] != nil else {
            throw RefreshFailure(description: "Child changes no longer refreshed their tracked parent Gitlink")
        }
        guard !(linkedState.fileChildren[root] ?? []).contains(where: { $0.name == "a.service" }) else {
            throw RefreshFailure(description: "Preserving Gitlink status exposed the child in parent Files")
        }
        let parentReadsAfter = await linkedBrowser.count(root)
        guard parentReadsAfter == parentReads else { throw RefreshFailure(description: "Child Git metadata unnecessarily reloaded parent Files") }
        print("Gitlinks without .gitmodules: parent Git status preserved; child Files hidden; no parent tree reread")
        print("Workspace refresh ownership/coalescing verification passed")
    }
}
