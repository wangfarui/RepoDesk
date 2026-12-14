import Foundation
@testable import RepoDesk

private actor ColdNavigationProvider: JavaLanguageProviding {
    nonisolated let events = AsyncStream<JavaLanguageProviderEvent> { $0.finish() }
    private(set) var requests = 0
    let delay: Duration
    let targets: [JavaNavigationTarget]
    init(delay: Duration = .seconds(3), targets: [JavaNavigationTarget] = []) {
        self.delay = delay
        self.targets = targets
    }
    func configure(_ settings: JavaIndexSettings) async {}
    func updateWorkspace(workspaceURL: URL?, repositories: [RegisteredRepository], projectJavaHome: String?, mavenUserSettingsFile: String?, mavenLocalRepositoryURL: URL?) async {}
    func prioritize(repositoryID: RegisteredRepository.ID) async {}
    func navigationTargets(repositoryID: RegisteredRepository.ID, request: JavaNavigationRequest) async -> [JavaNavigationTarget] {
        requests += 1
        try? await Task.sleep(for: delay)
        return targets
    }
    func searchSymbols(_ request: JavaSymbolSearchRequest) async -> [JavaNavigationTarget] { [] }
    func semanticTokens(repositoryID: RegisteredRepository.ID, fileURL: URL, text: String) async -> [JavaSemanticToken] { [] }
    func notifyFilesChanged(_ fileURLs: [URL]) async {}
    func setBackgroundIndexingPaused(_ paused: Bool) async {}
    func rebuildIndex(repositoryID: RegisteredRepository.ID) async {}
    func clearUnusedCaches() async {}
    func shutdown() async {}
}

@MainActor private final class NavigationWindowStore: WindowStateStoring {
    func state(for workspaceURL: URL) -> WorkspaceWindowState { .initial }
    func save(_ state: WorkspaceWindowState, for workspaceURL: URL) {}
}

@main @MainActor enum VerifyFirstClick {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-FirstClick-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("repo/src/main/java/example/Dao.java")
        let caller = source.deletingLastPathComponent().appendingPathComponent("Manager.java")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = "package example;\nclass Dao { public void searchPriceVersions() {} }"
        try Data(text.utf8).write(to: source)
        try Data("package example;\nclass Manager { Dao dao; void searchByPriceId() { dao.searchPriceVersions(); } }".utf8).write(to: caller)
        let repository = RegisteredRepository(displayName: "repo", relativePath: "repo", isPinned: false)
        let provider = ColdNavigationProvider()
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
                             selectedRepositoryID: repository.id, selectedSection: .files,
                             windowStateStore: NavigationWindowStore(), javaLanguageProvider: provider,
                             restoresWorkspaceOnLaunch: false)
        state.selectFile(source)
        while state.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
        let position = JavaSourcePosition(line: 1, character: ("class Dao { public void ").utf16.count)
        let start = ContinuousClock.now
        state.performJavaNavigation(action: .contextual, fileURL: source, position: position, documentText: text)
        while state.selectedFileURL != caller.standardizedFileURL {
            guard start.duration(to: .now) < .milliseconds(500) else {
                throw VerificationError(description: "First declaration click waited for the cold Java provider instead of opening its caller within 500ms")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        print("First declaration click: \(start.duration(to: .now))")
        let count = await provider.requests
        guard count == 0 else { throw VerificationError(description: "Source caller navigation unnecessarily started a slow semantic request") }

        // When a semantic session is ready, it must retain authority over the
        // source shortcut (e.g. additional callers through inherited bindings).
        let semanticCaller = caller.deletingLastPathComponent().appendingPathComponent("InheritedManager.java")
        try Data("package example; class InheritedManager {}".utf8).write(to: semanticCaller)
        let zero = JavaSourcePosition(line: 0, character: 0)
        let readyProvider = ColdNavigationProvider(delay: .milliseconds(10), targets: [JavaNavigationTarget(
            fileURL: semanticCaller, range: JavaSourceRange(start: zero, end: zero), selectionRange: nil,
            name: "inheritedCaller", detail: nil, containerName: "InheritedManager", kind: .method
        )])
        let readyState = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
                                  selectedRepositoryID: repository.id, selectedSection: .files,
                                  windowStateStore: NavigationWindowStore(), javaLanguageProvider: readyProvider,
                                  restoresWorkspaceOnLaunch: false)
        readyState.selectFile(source)
        while readyState.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
        readyState.javaIndexSnapshot = JavaIndexSnapshot(
            repositories: [JavaRepositoryIndexState(repositoryID: repository.id, displayName: "repo", phase: .ready,
                                                     progress: 1, detail: nil, branchName: nil, cacheBytes: 0)],
            activeRepositoryID: repository.id, runningJVMCount: 1, cacheBytes: 0, isBackgroundIndexingPaused: false
        )
        readyState.performJavaNavigation(action: .contextual, fileURL: source, position: position, documentText: text)
        let semanticStart = ContinuousClock.now
        while readyState.selectedFileURL != semanticCaller.standardizedFileURL {
            guard semanticStart.duration(to: .now) < .milliseconds(500) else {
                throw VerificationError(description: "Source shortcut incorrectly replaced the ready semantic result")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await readyProvider.requests == 1 else {
            throw VerificationError(description: "Ready semantic navigation was bypassed")
        }
        try await verifyReceiverFirstClick()
        print("First-click Java navigation verification passed")
    }

    private static func verifyReceiverFirstClick() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-Receiver-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = root.appendingPathComponent("repo/src/main/java")
        let dao = sources.appendingPathComponent("example/dao/OrderDao.java")
        let mapper = sources.appendingPathComponent("example/mapper/OrderMapper.java")
        try FileManager.default.createDirectory(at: dao.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = """
        package example.dao;
        import example.mapper.OrderMapper;
        class OrderDao {
            private OrderMapper mapper;
            void run() { mapper.queryIncompleteCounts(1L); }
        }
        """
        let mapperText = "package example.mapper; public interface OrderMapper { void queryIncompleteCounts(long id); }"
        try text.write(to: dao, atomically: true, encoding: .utf8)
        try mapperText.write(to: mapper, atomically: true, encoding: .utf8)
        let repository = RegisteredRepository(displayName: "repo", relativePath: "repo", isPinned: false)
        let provider = ColdNavigationProvider()
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
                             selectedRepositoryID: repository.id, selectedSection: .files,
                             windowStateStore: NavigationWindowStore(), javaLanguageProvider: provider,
                             restoresWorkspaceOnLaunch: false)
        state.selectFile(dao)
        while state.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
        let position = JavaSourcePosition(line: 4, character: ("    void run() { mapper.").utf16.count + 2)
        let start = ContinuousClock.now
        state.performJavaNavigation(action: .contextual, fileURL: dao, position: position, documentText: text)
        while state.selectedFileURL != mapper.standardizedFileURL {
            guard start.duration(to: .now) < .milliseconds(500) else {
                throw VerificationError(description: "Receiver invocation waited for the cold Java provider instead of opening the Mapper within 500ms")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await provider.requests == 0 else {
            throw VerificationError(description: "Receiver source navigation unnecessarily requested the semantic provider")
        }
        print("First receiver click: \(start.duration(to: .now))")

        // A ready JVM must not add latency to this deterministic field call.
        // Unsaved target text must also supply the range used by the shortcut.
        let editedMapper = "// unsaved header\n" + mapperText
        state.updateSelectedDocumentText(editedMapper)
        state.selectFile(dao)
        while state.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
        state.javaIndexSnapshot = JavaIndexSnapshot(
            repositories: [JavaRepositoryIndexState(repositoryID: repository.id, displayName: "repo", phase: .ready,
                                                     progress: 1, detail: nil, branchName: nil, cacheBytes: 0)],
            activeRepositoryID: repository.id, runningJVMCount: 1, cacheBytes: 0, isBackgroundIndexingPaused: false
        )
        state.performJavaNavigation(action: .declaration, fileURL: dao, position: position, documentText: text)
        let readyStart = ContinuousClock.now
        while state.selectedFileURL != mapper.standardizedFileURL {
            guard readyStart.duration(to: .now) < .milliseconds(500) else {
                throw VerificationError(description: "Ready receiver lookup waited for JDT")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard state.selectedSourceNavigationRequest?.range?.start.line == 1,
              await provider.requests == 0 else {
            throw VerificationError(description: "Receiver shortcut ignored an unsaved target or used JDT")
        }

        func request(_ source: String) -> JavaNavigationRequest {
            let offset = (source as NSString).range(of: "queryIncompleteCounts(1L)").location + 2
            let index = SourceLineIndex(text: source)
            let line = index.lineNumber(containingUTF16Offset: offset) - 1
            return JavaNavigationRequest(action: .contextual, fileURL: dao,
                position: JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line]), documentText: source)
        }
        let cases = [
            ("shadowed parameter", text.replacingOccurrences(of: "void run()", with: "void run(OtherMapper mapper)"), mapperText),
            ("shadowed local", text.replacingOccurrences(of: "void run() {", with: "void run() { OtherMapper mapper = create();"), mapperText),
            ("lambda binding", text.replacingOccurrences(of: "void run() {", with: "void run() { values.forEach(mapper -> {"), mapperText),
            ("receiver chain", text.replacingOccurrences(of: "{ mapper.query", with: "{ other.mapper.query"), mapperText),
            ("inherited method overloads", text, mapperText.replacingOccurrences(of: "interface OrderMapper {", with: "interface OrderMapper extends Base {")),
            ("declared overloads", text, mapperText.replacingOccurrences(of: "long id);", with: "long id); void queryIncompleteCounts(String id);")),
            ("argument count mismatch", text, mapperText.replacingOccurrences(of: "long id", with: "long id, long tenantId")),
            ("unresolved import", text.replacingOccurrences(of: "example.mapper.OrderMapper", with: "other.OrderMapper"), mapperText),
            ("type parameter shadow", text.replacingOccurrences(of: "class OrderDao {", with: "class OrderDao<OrderMapper> {"), mapperText),
            ("inherited member type", text.replacingOccurrences(of: "class OrderDao {", with: "class OrderDao extends Base {"), mapperText),
            ("static member type import", text.replacingOccurrences(of: "import example.mapper.OrderMapper;", with: "import static example.mapper.OrderMapper;"), mapperText),
            ("comment", text.replacingOccurrences(of: "mapper.queryIncompleteCounts(1L);", with: "/* mapper.queryIncompleteCounts(1L); */"), mapperText)
        ]
        for (label, source, destination) in cases {
            try destination.write(to: mapper, atomically: true, encoding: .utf8)
            let targets = await JavaWorkspaceNavigationFallback.receiverTargets(
                for: request(source), workspaceURL: root, repositories: [repository]
            )
            guard targets.isEmpty else { throw VerificationError(description: "Unsafe receiver shortcut for \(label): \(targets)") }
        }
        // Changes on disk must never reuse a stale source range.
        try ("// saved header\n" + mapperText).write(to: mapper, atomically: true, encoding: .utf8)
        let moved = await JavaWorkspaceNavigationFallback.receiverTargets(
            for: request(text), workspaceURL: root, repositories: [repository]
        )
        guard moved.first?.range.start.line == 1 else {
            throw VerificationError(description: "Receiver shortcut reused a stale disk target")
        }
        if let path = CommandLine.arguments.dropFirst().first {
            let file = URL(fileURLWithPath: path)
            let realText = try String(contentsOf: file, encoding: .utf8)
            let offset = (realText as NSString).range(of: "queryIncompleteCounts(batch)").location + 2
            let index = SourceLineIndex(text: realText)
            let line = index.lineNumber(containingUTF16Offset: offset) - 1
            let req = JavaNavigationRequest(action: .contextual, fileURL: file,
                position: JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line]), documentText: realText)
            let realRepository = RegisteredRepository(displayName: "real", relativePath: ".", isPinned: false)
            guard let sourceRange = file.path.range(of: "/src/") else {
                throw VerificationError(description: "Real source must be inside a Maven source tree")
            }
            let realRoot = URL(fileURLWithPath: String(file.path[..<sourceRange.lowerBound]))
            let realStart = ContinuousClock.now
            let targets = await JavaWorkspaceNavigationFallback.receiverTargets(
                for: req, workspaceURL: realRoot, repositories: [realRepository]
            )
            guard targets.count == 1, targets[0].fileURL.lastPathComponent == "SalesDispatchAccumulationMapper.java",
                  targets[0].range.start.line == 31 else { throw VerificationError(description: "Real-source Mapper did not resolve: \(targets)") }
            print("Real receiver source lookup: \(realStart.duration(to: .now)) -> \(targets[0].fileURL.lastPathComponent):32")
            let realProvider = ColdNavigationProvider()
            let realState = AppState(workspace: WorkspaceSummary(url: realRoot), repositories: [realRepository],
                selectedRepositoryID: realRepository.id, selectedSection: .files,
                windowStateStore: NavigationWindowStore(), javaLanguageProvider: realProvider, restoresWorkspaceOnLaunch: false)
            realState.selectFile(file)
            while realState.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
            let navigationStart = ContinuousClock.now
            realState.performJavaNavigation(action: .contextual, fileURL: file, position: req.position, documentText: realText)
            while realState.selectedFileURL != targets[0].fileURL {
                guard navigationStart.duration(to: .now) < .seconds(2) else {
                    throw VerificationError(description: "Real-source click waited for the cold Java provider")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard await realProvider.requests == 0, realState.selectedSourceNavigationRequest?.range?.start.line == 31 else {
                throw VerificationError(description: "Real-source click used JDT or opened the wrong range")
            }
            print("Real receiver full navigation: \(navigationStart.duration(to: .now)); semantic requests=0")
        }
    }
}
private struct VerificationError: Error, CustomStringConvertible { let description: String }
