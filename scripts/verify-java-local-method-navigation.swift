import Foundation
@testable import RepoDesk

private struct LocalNavigationError: Error, CustomStringConvertible { let description: String }

private actor LocalNavigationProvider: JavaLanguageProviding {
    nonisolated let events = AsyncStream<JavaLanguageProviderEvent> { $0.finish() }
    private(set) var requests = 0
    func configure(_ settings: JavaIndexSettings) async {}
    func updateWorkspace(workspaceURL: URL?, repositories: [RegisteredRepository], projectJavaHome: String?, mavenUserSettingsFile: String?, mavenLocalRepositoryURL: URL?) async {}
    func prioritize(repositoryID: RegisteredRepository.ID) async {}
    func navigationTargets(repositoryID: RegisteredRepository.ID, request: JavaNavigationRequest) async -> [JavaNavigationTarget] {
        requests += 1
        try? await Task.sleep(for: .seconds(3))
        return []
    }
    func searchSymbols(_ request: JavaSymbolSearchRequest) async -> [JavaNavigationTarget] { [] }
    func semanticTokens(repositoryID: RegisteredRepository.ID, fileURL: URL, text: String) async -> [JavaSemanticToken] { [] }
    func notifyFilesChanged(_ fileURLs: [URL]) async {}
    func setBackgroundIndexingPaused(_ paused: Bool) async {}
    func rebuildIndex(repositoryID: RegisteredRepository.ID) async {}
    func clearUnusedCaches() async {}
    func shutdown() async {}
}

@MainActor private final class LocalNavigationWindowStore: WindowStateStoring {
    func state(for workspaceURL: URL) -> WorkspaceWindowState { .initial }
    func save(_ state: WorkspaceWindowState, for workspaceURL: URL) {}
}

@main @MainActor enum VerifyLocalMethodNavigation {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-LocalMethods-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Manager.java")
        let repository = RegisteredRepository(displayName: "repo", relativePath: ".", isPinned: false)
        let source = """
        class Manager {
            Result review(long tenantId, long userId, long deliveryId) {
                return reviewOne(tenantId, userId, deliveryId);
            }
            // reviewOne(long tenantId, long userId, long deliveryId)
            String label = "reviewOne(1, 2, 3)";
            private Result reviewOne(long tenantId, long userId, long deliveryId) {
                Result result = new Result();
                reviewOne(tenantId, userId, result);
                return result;
            }
            private String reviewOne(long tenantId, long userId, Result result) { return ""; }
            void uncertain() { reviewOne(tenant(), user(), unknown()); }
            void explicit(long tenantId, long userId, long deliveryId) {
                this.reviewOne(tenantId, userId, deliveryId);
            }
            class Nested {
                void run() { reviewOne(1L); }
                private void reviewOne(long value) {}
            }
        }
        """
        try Data(source.utf8).write(to: file)
        func request(_ text: String, _ needle: String, action: JavaNavigationAction = .contextual) -> JavaNavigationRequest {
            let offset = (text as NSString).range(of: needle).location
            let index = SourceLineIndex(text: text)
            let line = index.lineNumber(containingUTF16Offset: offset) - 1
            return JavaNavigationRequest(action: action, fileURL: file,
                                         position: JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line] + 1),
                                         documentText: text)
        }
        func targets(_ req: JavaNavigationRequest) async -> [JavaNavigationTarget] {
            await JavaWorkspaceNavigationFallback.targets(for: req, workspaceURL: root, repositories: [repository])
        }
        let call = request(source, "reviewOne(tenantId, userId, deliveryId)")
        let resolved = await targets(call)
        try require(resolved.count == 1 && resolved[0].range.start.line == 6,
                    "reviewOne(long,long,long) did not resolve its declaration (not its first call): \(resolved)")
        let nestedCall = await targets(request(source, "reviewOne(tenantId, userId, result)"))
        try require(nestedCall.count == 1 && nestedCall[0].range.start.line == 11,
                    "Object argument did not select the other overload")
        let uncertain = await targets(request(source, "reviewOne(tenant(), user(), unknown())"))
        try require(uncertain.count == 2 && uncertain.allSatisfy { $0.detail?.contains("long tenantId") == true },
                    "Unresolved overloads must offer declarations with parameter signatures")
        let explicit = await targets(request(source, "reviewOne(tenantId, userId, deliveryId);\n    }\n    class"))
        try require(explicit.count == 1 && explicit[0].range.start.line == 6, "this.method did not resolve")
        let nested = await targets(request(source, "reviewOne(1L)"))
        try require(nested.count == 1 && nested[0].range.start.line == 18, "Nested type resolved an outer method")
        let definition = await targets(request(source, "reviewOne(long tenantId", action: .declaration))
        // The first such text is a comment, which must never be navigable.
        try require(definition.isEmpty, "Comment text was treated as a method")
        let unsaved = "// unsaved header 😀\n" + source
        let moved = await targets(request(unsaved, "reviewOne(tenantId, userId, deliveryId)"))
        try require(moved.count == 1 && moved[0].range.start.line == 7, "Resolver ignored the unsaved document")
        for (label, text, needle, expectedCount) in [
            ("arity", "class Manager { void run() { go(); } void go() {} void go(long id) {} }", "go();", 1),
            ("null ambiguity", "class Manager { void run() { go(null); } void go(String s) {} void go(Result r) {} }", "go(null)", 2),
            ("literal comma", "class Manager { void run() { go(\"a,b\"); } void go(String s) {} void go(long n) {} }", "go(\"a,b\")", 1),
            ("hex literal", "class Manager { void run() { go(0xdead); } void go(int n) {} void go(double n) {} }", "go(0xdead)", 1),
            ("foreign receiver", "class Manager { void run() { other.go(); } void go() {} }", "go();", 0),
            ("incomplete edit", "} class Manager { void run() { go(); } void go() {} }", "go();", 1),
            ("inherited overload", "class Manager extends Base { void run() { go(unknown()); } void go(long n) {} }", "go(unknown())", 0),
            ("anonymous boundary", "class Manager { void run() { new Runnable() { void work() { go(); } }; } void go() {} }", "go();", 0),
            ("closed block", "class Manager { void run(String v) { { long v = 1L; } go(v); } void go(String s) {} void go(long n) {} }", "go(v)", 1),
            ("annotated signature", "class Manager { void run(String v) { go(v); } void go(@Mark(value=\"a,b\") final String s) {} void go(long n) {} }", "go(v)", 1),
            ("varargs ambiguity", "class Manager { void run() { go(1); } void go(long n) {} void go(int... ns) {} }", "go(1)", 2)
        ] {
            // Use the local resolver directly to avoid intentionally unrelated
            // repository fixtures contributing fallback candidates.
            let actual = JavaLocalMethodNavigationResolver.targets(for: request(text, needle))
            try require(actual.count == expectedCount, "\(label): unexpected targets \(actual)")
            if label == "closed block" || label == "annotated signature" {
                try require(actual.first?.detail?.contains("String") == true, "\(label): selected the wrong type")
            }
            if label == "hex literal" {
                try require(actual.first?.detail == "(int n)", "Hex digit d was mistaken for a double suffix")
            }
        }

        let provider = LocalNavigationProvider()
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: [repository],
                             selectedRepositoryID: repository.id, selectedSection: .files,
                             windowStateStore: LocalNavigationWindowStore(), javaLanguageProvider: provider,
                             restoresWorkspaceOnLaunch: false)
        state.selectFile(file)
        while state.isLoadingDocument { try await Task.sleep(for: .milliseconds(5)) }
        let start = ContinuousClock.now
        state.performJavaNavigation(action: call.action, fileURL: file, position: call.position, documentText: source)
        while state.selectedSourceNavigationRequest?.range?.start.line != 6 {
            try require(start.duration(to: .now) < .milliseconds(500), "Local invocation waited for the cold Java server")
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(await provider.requests == 0, "Local navigation unnecessarily started a semantic request")
        try require(state.navigateFileBack(), "Local jump did not record navigation history")
        try require(state.selectedSourceNavigationRequest?.range?.start == call.position, "Back did not restore the call position")
        try require(state.navigateFileForward(), "Local jump forward history was lost")
        try require(state.selectedSourceNavigationRequest?.range?.start.line == 6, "Forward did not restore the definition")

        state.updateSelectedDocumentText(unsaved)
        let unsavedCall = request(unsaved, "reviewOne(tenantId, userId, deliveryId)")
        state.performJavaNavigation(action: unsavedCall.action, fileURL: file, position: unsavedCall.position, documentText: unsaved)
        let unsavedStart = ContinuousClock.now
        while state.selectedSourceNavigationRequest?.range?.start.line != 7 {
            try require(unsavedStart.duration(to: .now) < .milliseconds(500), "Dirty editor waited for project indexing")
            try await Task.sleep(for: .milliseconds(5))
        }
        let ambiguousCall = request(unsaved, "reviewOne(tenant(), user(), unknown())")
        state.performJavaNavigation(action: ambiguousCall.action, fileURL: file, position: ambiguousCall.position, documentText: unsaved)
        let candidateStart = ContinuousClock.now
        while state.javaNavigationResultPresentation == nil {
            try require(candidateStart.duration(to: .now) < .milliseconds(500), "Cold overload selection waited for project indexing")
            try await Task.sleep(for: .milliseconds(5))
        }
        let choices = state.javaNavigationResultPresentation!.targets
        try require(choices.count == 2 && choices.allSatisfy { $0.methodSignature?.hasPrefix("reviewOne(") == true },
                    "Overload popup omitted live parameter signatures")
        state.selectJavaNavigationTarget(choices[1])
        try require(state.selectedSourceNavigationRequest?.range?.start.line == 12, "Selecting a candidate did not open its declaration")
        try require(await provider.requests == 0, "Dirty source/candidates unnecessarily started a semantic request")

        if let path = CommandLine.arguments.dropFirst().first {
            let realFile = URL(fileURLWithPath: path)
            let realText = try String(contentsOf: realFile, encoding: .utf8)
            let req = request(realText, "reviewOne(tenantId, userId, deliveryId)")
            let realRequest = JavaNavigationRequest(action: req.action, fileURL: realFile, position: req.position, documentText: realText)
            let actual = JavaLocalMethodNavigationResolver.targets(for: realRequest)
            try require(actual.count == 1 && actual[0].detail == "(long tenantId, long userId, long deliveryId)",
                        "Real SalesDeliveryReviewManager invocation did not resolve its exact signature: \(actual)")
            print("Real source: reviewOne call at line \(req.position.line + 1) -> definition at line \(actual[0].range.start.line + 1)")
        }
        print("Local method invocation, overload signatures, unsaved source and cold-session history verification passed")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw LocalNavigationError(description: message) }
    }
}
