import Foundation
@testable import RepoDesk

private struct ResourceVerificationError: Error, CustomStringConvertible { let description: String }

private actor ResourceSession: JavaLanguageServerSession {
    nonisolated let events: AsyncStream<JavaLanguageServerEvent>
    private let continuation: AsyncStream<JavaLanguageServerEvent>.Continuation
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var closed: Set<URL> = []

    init() {
        let pair = AsyncStream<JavaLanguageServerEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }
    func start(configuration: JavaLanguageServerConfiguration) async throws { starts += 1 }
    func waitUntilReady(timeout: Duration) async throws {}
    func shutdown() async { stops += 1 }
    func openOrUpdateDocument(fileURL: URL, text: String) async throws {}
    func closeDocument(fileURL: URL) async { closed.insert(fileURL) }
    func navigationTargets(for request: JavaNavigationRequest) async throws -> [JavaNavigationTarget] { [] }
    func searchSymbols(query: String, scope: JavaSymbolSearchScope) async throws -> [JavaNavigationTarget] { [] }
    func semanticTokens(fileURL: URL, text: String) async throws -> [JavaSemanticToken] { [] }
    func notifyFilesChanged(_ fileURLs: [URL]) async {}
    func burst() {
        for value in 0..<128 { continuation.yield(.progress(fraction: Double(value) / 128, detail: "progress")) }
        continuation.yield(.status(type: "Message", message: "burst-finished"))
    }
}

private actor ResourceSnapshots {
    private var latest = JavaIndexSnapshot.idle
    func record(_ snapshot: JavaIndexSnapshot) { latest = snapshot }
    func snapshot() -> JavaIndexSnapshot { latest }
}

@main enum VerifyResourcePerformance {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-Resources-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await verifyIncrementalSearch(root.appendingPathComponent("search", isDirectory: true))
        try verifyDiffReuse(root.appendingPathComponent("diff", isDirectory: true))
        try await verifyLanguageLifecycle(root.appendingPathComponent("java", isDirectory: true))
        print("Resource/cache performance verification passed")
    }

    private static func verifyIncrementalSearch(_ root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for number in 0..<1500 {
            try Data().write(to: root.appendingPathComponent("IndexedFile\(number).java"))
        }
        let scope = RepositoryFileScope(rootURL: root, excludesNestedRepositories: true)
        let search = FileSystemWorkspaceSearch()
        let cold = ContinuousClock.now
        let first = await search.search(in: root, query: "IndexedFile", limit: 2000, scope: scope)
        try require(first.count == 1500, "Initial filename inventory lost files")
        print("Filename cold inventory: \(cold.duration(to: .now))")
        let warm = ContinuousClock.now
        for _ in 0..<5 {
            let result = await search.search(in: root, query: "IndexedFile", limit: 100, scope: scope)
            try require(result.count == 100, "Warm filename lookup lost matches")
        }
        try require(warm.duration(to: .now) < .seconds(1), "Warm filename queries repeatedly traversed the directory tree")
        print("Five filename inventory lookups: \(warm.duration(to: .now))")
        let added = root.appendingPathComponent("NewNeedle.java")
        try Data().write(to: added)
        await WorkspaceFileIndex.shared.invalidate([added], fullRescan: false)
        let result = await search.search(in: root, query: "NewNeedle", limit: 100, scope: scope)
        try require(result.map(\.url) == [added], "Incremental filename inventory missed a new file")
        try FileManager.default.removeItem(at: added)
        await WorkspaceFileIndex.shared.invalidate([added], fullRescan: false)
        let removed = await search.search(in: root, query: "NewNeedle", limit: 100, scope: scope)
        try require(removed.isEmpty, "Incremental filename inventory retained a deleted file")
        let nested = root.appendingPathComponent("ordinary", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let nestedFile = nested.appendingPathComponent("NestedNeedle.java")
        try Data().write(to: nestedFile)
        await WorkspaceFileIndex.shared.invalidate([nested], fullRescan: false)
        let ordinary = await search.search(in: root, query: "NestedNeedle", limit: 100, scope: scope)
        try require(ordinary.count == 1, "An ordinary directory disappeared from filename search")
        try FileManager.default.createDirectory(at: nested.appendingPathComponent(".git"), withIntermediateDirectories: true)
        await WorkspaceFileIndex.shared.invalidate([nested], fullRescan: false)
        let hidden = await search.search(in: root, query: "NestedNeedle", limit: 100, scope: scope)
        try require(hidden.isEmpty, "Converting a directory to a Git repository retained parent search results")
        // A persisted inventory must also notice changes made while no in-memory inventory exists.
        await WorkspaceFileIndex.shared.releaseUnusedResources()
        let offline = root.appendingPathComponent("OfflineNeedle.java")
        try Data().write(to: offline)
        let restored = await search.search(in: root, query: "OfflineNeedle", limit: 100, scope: scope)
        try require(restored.map { $0.url.resolvingSymlinksInPath().path } == [offline.resolvingSymlinksInPath().path], "Persisted inventory ignored an offline directory change: actual=\(restored.map { $0.url.path }) expected=\(offline.path)")
    }

    private static func verifyDiffReuse(_ root: URL) throws {
        let git = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git.appendingPathComponent("refs/heads"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        try Data("first".utf8).write(to: git.appendingPathComponent("refs/heads/main"))
        try Data("index".utf8).write(to: git.appendingPathComponent("index"))
        let file = root.appendingPathComponent("Example.java")
        try Data("one".utf8).write(to: file)
        let selection = GitChangeSelection(path: "Example.java", kind: .changes)
        let first = GitFileDiffCache.Key(repositoryURL: root, selection: selection, ignoresWhitespace: false)
        let diff = GitFileDiff(path: selection.path, originalPath: nil, oldLabel: "old", newLabel: "new",
                               oldLines: ["old"], newLines: ["one"], hunks: [], isBinary: false)
        var cache = GitFileDiffCache()
        cache.insert(diff, for: first)
        try require(cache.value(for: first) == diff, "A repeated diff was not reusable")
        try Data("changed contents".utf8).write(to: file)
        let changed = GitFileDiffCache.Key(repositoryURL: root, selection: selection, ignoresWhitespace: false)
        try require(first != changed && cache.value(for: changed) == nil, "Diff cache reused old working-tree content")
        try Data("new index contents".utf8).write(to: git.appendingPathComponent("index"))
        let staged = GitFileDiffCache.Key(repositoryURL: root, selection: selection, ignoresWhitespace: false)
        try require(staged != changed, "Staging did not change the diff cache revision")
        try Data("different-commit".utf8).write(to: git.appendingPathComponent("refs/heads/main"))
        let committed = GitFileDiffCache.Key(repositoryURL: root, selection: selection, ignoresWhitespace: false)
        try require(staged != committed, "Commit changes did not change the diff cache revision")
        cache.invalidate(repositoryPaths: [root.path])
        try require(cache.value(for: first) == nil, "Repository-specific invalidation retained a diff")
    }

    private static func verifyLanguageLifecycle(_ root: URL) async throws {
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("<project/>".utf8).write(to: repo.appendingPathComponent("pom.xml"))
        let cache = JavaLanguageCacheStore(rootURL: root.appendingPathComponent("cache", isDirectory: true))
        let directory = try cache.dataDirectory(for: repo)
        for number in 0..<2500 { try Data([1]).write(to: directory.appendingPathComponent("\(number).index")) }
        let session = ResourceSession()
        let engine = JavaLanguageEngine(cacheStore: cache, backgroundDelay: .zero, sessionFactory: { session })
        let repository = RegisteredRepository(displayName: "repo", relativePath: "repo", isPinned: false)
        let recorder = ResourceSnapshots()
        let recording = Task {
            for await event in engine.events {
                if case .snapshot(let snapshot) = event { await recorder.record(snapshot) }
            }
        }
        defer { recording.cancel() }
        await engine.updateWorkspace(workspaceURL: root, repositories: [repository], projectJavaHome: nil, mavenUserSettingsFile: nil)
        _ = await engine.semanticTokens(repositoryID: repository.id, fileURL: repo.appendingPathComponent("Example.java"), text: "class Example {}")
        try await Task.sleep(for: .milliseconds(60))
        let startsBeforeNavigation = await session.starts
        try require(startsBeforeNavigation == 0, "Discovery or semantic coloring eagerly started a JVM")
        let request = JavaNavigationRequest(action: .references, fileURL: repo.appendingPathComponent("Example.java"),
                                             position: JavaSourcePosition(line: 0, character: 6), documentText: "class Example {}")
        _ = await engine.navigationTargets(repositoryID: repository.id, request: request)
        await engine.updateWorkspace(workspaceURL: root, repositories: [repository], projectJavaHome: nil, mavenUserSettingsFile: nil)
        let startsAfterReuse = await session.starts
        try require(startsAfterReuse == 1, "An unchanged workspace configuration restarted its live context")
        let burst = ContinuousClock.now
        await session.burst()
        while await recorder.snapshot().repositories.first?.detail != "burst-finished" {
            try require(burst.duration(to: .now) < .seconds(3), "Java progress notifications repeatedly scanned disk caches")
            try await Task.sleep(for: .milliseconds(5))
        }
        print("128 Java progress notifications: \(burst.duration(to: .now))")
        await engine.clearUnusedCaches()
        try require(FileManager.default.fileExists(atPath: directory.path), "Cleanup deleted a live language-server cache")
        await engine.retainDocuments([])
        let closed = await session.closed
        try require(closed.contains(request.fileURL), "Closing a tab did not close its language-server working copy")
        let closedStops = await session.stops
        try require(closedStops == 1, "Closing the last Java tab did not release its idle JVM")
        await engine.clearUnusedCaches()
        try require(!FileManager.default.fileExists(atPath: directory.path), "An unused cache could not be cleaned after releasing its JVM")
        _ = await engine.navigationTargets(repositoryID: repository.id, request: request)
        try await Task.sleep(for: .milliseconds(50))
        await engine.releaseUnusedResources()
        let stops = await session.stops
        try require(stops == 2, "Idle Java service was not released under memory pressure")
        await engine.shutdown()
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ResourceVerificationError(description: message) }
    }
}
