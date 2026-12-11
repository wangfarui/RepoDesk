import Foundation
@testable import RepoDesk

private struct EnumReferenceError: Error, CustomStringConvertible { let description: String }

private actor EnumNavigationProvider: JavaLanguageProviding {
    nonisolated let events = AsyncStream<JavaLanguageProviderEvent> { $0.finish() }
    private(set) var actions: [JavaNavigationAction] = []
    let targets: [JavaNavigationTarget]
    init(targets: [JavaNavigationTarget] = []) { self.targets = targets }
    func configure(_ settings: JavaIndexSettings) async {}
    func updateWorkspace(workspaceURL: URL?, repositories: [RegisteredRepository], projectJavaHome: String?, mavenUserSettingsFile: String?, mavenLocalRepositoryURL: URL?) async {}
    func prioritize(repositoryID: RegisteredRepository.ID) async {}
    func navigationTargets(repositoryID: RegisteredRepository.ID, request: JavaNavigationRequest) async -> [JavaNavigationTarget] {
        actions.append(request.action)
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

@MainActor private final class EnumWindowStore: WindowStateStoring {
    func state(for workspaceURL: URL) -> WorkspaceWindowState { .initial }
    func save(_ state: WorkspaceWindowState, for workspaceURL: URL) {}
}

@main @MainActor enum VerifyEnumReferences {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-EnumReferences-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = RegisteredRepository(displayName: "repo", relativePath: "repo", isPinned: false)
        let enumFile = root.appendingPathComponent("repo/client/src/main/java/sample/Topic.java")
        let source = """
        package sample;
        public enum Topic {
            SALES_DELIVERY_ORDER_CREATED("created"), OTHER("other");
            Topic(String tag) {}
        }
        """
        let consumers = [
            "repo/biz/src/main/java/other/Publisher.java": """
            package other;
            import sample.Topic;
            class Publisher {
                Object topic = Topic.SALES_DELIVERY_ORDER_CREATED;
                // Topic.SALES_DELIVERY_ORDER_CREATED
                String text = "Topic.SALES_DELIVERY_ORDER_CREATED";
            }
            """,
            "repo/handler/src/main/java/other/Handler.java": """
            package other;
            import static sample.Topic.SALES_DELIVERY_ORDER_CREATED;
            class Handler { Object topic = SALES_DELIVERY_ORDER_CREATED; }
            """,
            "repo/handler/src/test/java/other/Wildcard.java": """
            package other;
            import static sample.Topic.*;
            class Wildcard { Object topic = SALES_DELIVERY_ORDER_CREATED; }
            """,
            "repo/biz/src/main/java/other/Unrelated.java": """
            package other;
            import different.Topic;
            class Unrelated { Object topic = Topic.SALES_DELIVERY_ORDER_CREATED; }
            """,
            "repo/biz/src/main/java/other/Shadowed.java": """
            package other;
            import static sample.Topic.SALES_DELIVERY_ORDER_CREATED;
            class Shadowed {
                int SALES_DELIVERY_ORDER_CREATED;
                int value = SALES_DELIVERY_ORDER_CREATED;
            }
            """,
            "repo/biz/src/main/java/other/LocalType.java": """
            package other;
            import sample.Topic;
            class LocalType {
                enum Topic { SALES_DELIVERY_ORDER_CREATED; }
                Object value = Topic.SALES_DELIVERY_ORDER_CREATED;
            }
            """,
            "outside/src/main/java/other/Outside.java": """
            package other;
            class Outside { Object topic = sample.Topic.SALES_DELIVERY_ORDER_CREATED; }
            """
        ]
        for (path, text) in consumers.merging(["repo/client/src/main/java/sample/Topic.java": source], uniquingKeysWith: { _, new in new }) {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let offset = (source as NSString).range(of: "SALES_DELIVERY_ORDER_CREATED").location
        let index = SourceLineIndex(text: source)
        let line = index.lineNumber(containingUTF16Offset: offset) - 1
        let request = JavaNavigationRequest(action: .contextual, fileURL: enumFile,
            position: JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line] + 1), documentText: source)
        let targets = await JavaWorkspaceNavigationFallback.targets(for: request, workspaceURL: root,
            repositories: [repository, RegisteredRepository(displayName: "outside", relativePath: "outside", isPinned: false)])
        try require(targets.count == 3, "Expected 3 enum references across repository modules; got \(targets.count): \(targets)")
        try require(Set(targets.map { $0.fileURL.lastPathComponent }) == ["Publisher.java", "Handler.java", "Wildcard.java"], "Wrong reference files")
        try require(targets.first { $0.fileURL.lastPathComponent == "Publisher.java" }?.range.start.line == 3,
                    "Qualified reference did not preserve its source line")

        // Exercise the same AppState entry point as the native Command-click.
        let provider = EnumNavigationProvider()
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
            selectedRepositoryID: repository.id, selectedSection: .files,
            windowStateStore: EnumWindowStore(), javaLanguageProvider: provider, restoresWorkspaceOnLaunch: false)
        state.selectFile(enumFile)
        try await waitForDocument(state)
        state.performJavaNavigation(action: .contextual, fileURL: enumFile, position: request.position, documentText: source)
        try await waitForPresentation(state)
        try require(state.javaNavigationResultPresentation?.targets.count == 3, "Command-click did not present all references")
        try require(state.javaNavigationResultPresentation?.title.contains("Topic.SALES_DELIVERY_ORDER_CREATED") == true, "Missing enum member title")
        try require(await provider.actions == [.references], "Enum lookup did not request semantic references before using its source fallback")
        state.selectJavaNavigationTarget(targets[0])
        try require(state.selectedFileURL == targets[0].fileURL, "Selecting a reference did not open the caller")
        try require(state.selectedSourceNavigationRequest?.range == targets[0].range, "Reference navigation lost its exact range")
        try await waitForDocument(state)
        try require(state.navigateFileBack(), "Reference jump did not record navigation history")
        try require(state.selectedFileURL == enumFile.standardizedFileURL, "Back did not return to the enum")
        try await waitForDocument(state)

        // A ready session must receive an explicit references request, retain
        // semantic bindings, and never expose results in another repository.
        let outside = JavaNavigationTarget(fileURL: root.appendingPathComponent("outside/src/main/java/other/Outside.java"),
            range: targets[0].range, selectionRange: nil, name: request.documentText, detail: nil, containerName: nil, kind: nil)
        let semanticProvider = EnumNavigationProvider(targets: [targets[0], outside])
        let readyState = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
            selectedRepositoryID: repository.id, selectedSection: .files,
            windowStateStore: EnumWindowStore(), javaLanguageProvider: semanticProvider, restoresWorkspaceOnLaunch: false)
        readyState.selectFile(enumFile)
        try await waitForDocument(readyState)
        readyState.javaIndexSnapshot = JavaIndexSnapshot(
            repositories: [JavaRepositoryIndexState(repositoryID: repository.id, displayName: "repo", phase: .ready,
                progress: 1, detail: nil, branchName: nil, cacheBytes: 0)],
            activeRepositoryID: repository.id, runningJVMCount: 1, cacheBytes: 0, isBackgroundIndexingPaused: false)
        readyState.performJavaNavigation(action: .contextual, fileURL: enumFile, position: request.position, documentText: source)
        try await waitForPresentation(readyState)
        try require(await semanticProvider.actions == [.references], "Enum click did not ask the semantic provider for references")
        try require(readyState.javaNavigationResultPresentation?.targets.count == 1, "Semantic results escaped the repository scope or bypassed the single-reference popup")

        // Declaration grammar: no arguments, annotations, constant bodies,
        // nested enums, and non-ASCII text before the symbol.
        for text in [
            "enum Topic { SALES_DELIVERY_ORDER_CREATED, OTHER; }",
            "enum Topic { @Deprecated SALES_DELIVERY_ORDER_CREATED; }",
            "enum Topic { @Mark(value=\"x\") SALES_DELIVERY_ORDER_CREATED(1) { void run() {} }; Topic(int x) {} }",
            "class Outer { enum Topic { SALES_DELIVERY_ORDER_CREATED; } }",
            "// 中文 😀\nenum Topic { SALES_DELIVERY_ORDER_CREATED; }"
        ] {
            let declarationRequest = makeRequest(text: text, fileURL: enumFile)
            try require(JavaEnumReferenceResolver.declaration(for: declarationRequest)?.name == "SALES_DELIVERY_ORDER_CREATED", "Enum declaration grammar was not recognized: \(text)")
        }
        let declarationOnly = JavaNavigationRequest(action: .declaration, fileURL: enumFile, position: request.position, documentText: source)
        try require(JavaEnumReferenceResolver.declaration(for: declarationOnly) == nil, "Explicit declaration navigation was changed")
        let symbols = try JSONValue(any: [[
            "kind": 10, "selectionRange": ["start": ["line": 1, "character": 12], "end": ["line": 1, "character": 17]],
            "children": [["kind": 22, "selectionRange": [
                "start": ["line": request.position.line, "character": request.position.character - 1],
                "end": ["line": request.position.line, "character": request.position.character + 28]
            ]]]
        ]])
        try require(JDTLanguageServerSession.isEnumMemberDeclaration(in: symbols, at: request.position), "JDT enum member symbol was ignored")
        try require(!JDTLanguageServerSession.isEnumDeclaration(in: symbols, at: request.position), "Enum member was confused with its type declaration")
        for text in ["class Topic { String SALES_DELIVERY_ORDER_CREATED; }", "// SALES_DELIVERY_ORDER_CREATED\nenum Topic { OTHER; }"] {
            try require(JavaEnumReferenceResolver.declaration(for: makeRequest(text: text, fileURL: enumFile)) == nil, "Non-enum declaration became an enum reference search")
        }

        let declaration = JavaEnumReferenceResolver.declaration(for: request)!
        let publisher = root.appendingPathComponent("repo/biz/src/main/java/other/Publisher.java")
        let unsavedPublisher = "package other;\nimport sample.Topic;\nclass Publisher {\n Object a = Topic.SALES_DELIVERY_ORDER_CREATED;\n Object b = Topic.SALES_DELIVERY_ORDER_CREATED;\n}"
        let unsavedTargets = JavaEnumReferenceResolver.targets(for: request, declaration: declaration,
            repositoryURL: root.appendingPathComponent("repo"), documents: [publisher: unsavedPublisher])
        try require(unsavedTargets.count == 4, "Unsaved caller buffer was ignored")

        // Nested repositories and generated outputs stay outside source scope.
        let nested = root.appendingPathComponent("repo/nested/.git")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        for path in ["repo/nested/Generated.java", "repo/target/Generated.java", "repo/build/Generated.java"] {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("class Generated { Object a = sample.Topic.SALES_DELIVERY_ORDER_CREATED; }".utf8).write(to: file)
        }
        let scoped = JavaEnumReferenceResolver.targets(for: request, declaration: declaration, repositoryURL: root.appendingPathComponent("repo"))
        try require(scoped.count == 3, "Nested Git repository or generated output leaked into references")

        state.selectFile(publisher)
        try await waitForDocument(state)
        state.updateSelectedDocumentText(unsavedPublisher)
        state.selectFile(enumFile)
        try await waitForDocument(state)
        state.performJavaNavigation(action: .contextual, fileURL: enumFile, position: request.position, documentText: source)
        try await waitForPresentation(state)
        try require(state.javaNavigationResultPresentation?.targets.count == 4, "Command-click did not use the other tab's unsaved text")

        let unusedSource = source.replacingOccurrences(of: "SALES_DELIVERY_ORDER_CREATED", with: "UNUSED")
        state.updateSelectedDocumentText(unusedSource)
        state.javaNavigationResultPresentation = nil
        state.performJavaNavigation(action: .contextual, fileURL: enumFile, position: request.position, documentText: unusedSource)
        try await waitForPresentation(state)
        try require(state.javaNavigationResultPresentation?.targets.isEmpty == true, "Zero references did not produce an empty usage popup")
        print("Java enum references verification passed")
    }

    private static func makeRequest(text: String, fileURL: URL) -> JavaNavigationRequest {
        let offset = (text as NSString).range(of: "SALES_DELIVERY_ORDER_CREATED").location
        let index = SourceLineIndex(text: text)
        let line = index.lineNumber(containingUTF16Offset: offset) - 1
        return JavaNavigationRequest(action: .contextual, fileURL: fileURL,
            position: JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line] + 1), documentText: text)
    }

    private static func waitForPresentation(_ state: AppState) async throws {
        let start = ContinuousClock.now
        while state.javaNavigationResultPresentation == nil {
            try require(start.duration(to: .now) < .seconds(2), "No enum references popup: \(state.jumpToSourceErrorMessage ?? "no error")")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func waitForDocument(_ state: AppState) async throws {
        let start = ContinuousClock.now
        while state.isLoadingDocument {
            try require(start.duration(to: .now) < .seconds(2), "Document did not finish loading: \(state.selectedFileURL?.path ?? "none")")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw EnumReferenceError(description: message) }
    }
}
