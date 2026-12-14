import Foundation

private struct SearchVerificationError: Error, CustomStringConvertible {
    let description: String
}

@main
enum VerifyWorkspaceTextSearch {
    static func main() async throws {
        try verifyFiltersAndGroups()
        try verifySessionRetention()
        try await verifySearchBeforeLimit()
        print("Workspace text search passed (file groups, default/bulk/streamed folding, stable fold navigation, multi-type filtering, limits, scopes)")
    }

    @MainActor
    private static func verifySessionRetention() throws {
        let scope = RepositoryFileScope(rootURL: URL(fileURLWithPath: "/workspace"))
        let session = WorkspaceTextSearchSession()
        try expect(session.prepare(scope: scope), "Initial search scope was not prepared")
        let filter = WorkspaceTextSearchFileFilter(extensions: ["java"])
        try expect(session.updateCriteria(query: "needle", fileFilter: filter), "Initial criteria did not submit a search")
        session.expansion.setAllExpanded(true)
        session.expansion.toggle("/workspace/closed.java")
        session.selection.index = 8
        session.viewport.offset = 420
        let viewport = session.viewport
        try expect(!session.prepare(scope: scope) && !session.updateCriteria(query: "needle", fileFilter: filter), "Reopening unchanged search started a new search")
        try expect(session.query == "needle" && session.fileFilter == filter && session.selection.index == 8,
                   "Reopening search lost the query, types or selected match")
        try expect(session.expansion.isExpanded("/workspace/open.java") && !session.expansion.isExpanded("/workspace/closed.java")
                   && session.viewport === viewport && session.viewport.offset == 420, "Reopening lost folding or exact viewport state")
        // TextField bindings change the visible field before submitting the new criteria.
        session.query = "changed"
        try expect(session.updateCriteria(query: session.query, fileFilter: filter), "Editing the bound query failed to trigger a new search")
        try expect(session.selection.index == 0 && session.viewport.offset == 0 && session.viewport !== viewport
                   && !session.expansion.isExpanded("/workspace/open.java"), "Changing query did not reset the presentation")
        session.expansion.setAllExpanded(true)
        session.fileFilter = WorkspaceTextSearchFileFilter(extensions: ["xml"])
        try expect(session.updateCriteria(query: session.query, fileFilter: session.fileFilter)
                   && !session.expansion.isExpanded("/workspace/open.java"), "Changing bound file types retained old expansion")
        let repositoryScope = RepositoryFileScope(rootURL: scope.rootURL, excludesNestedRepositories: true)
        try expect(session.prepare(scope: repositoryScope) && session.query.isEmpty && session.fileFilter.extensions.isEmpty,
                   "Workspace/repository scope changes sharing one root retained search state")
        session.reset()
        try expect(session.scope == nil && WorkspaceTextSearchSession().query.isEmpty, "A new application session restored old criteria")
    }

    private static func verifyFiltersAndGroups() throws {
        let parsed = WorkspaceTextSearchFileFilter.parseExtensions(" .JAVA, *.xml；sql yaml .java ")
        try expect(parsed == ["java", "xml", "sql", "yaml"], "Extension input was not normalized/deduplicated")
        for invalid in ["src/*.java", "*", ".", "*.tar.gz"] {
            try expect(WorkspaceTextSearchFileFilter.parseExtensions(invalid) == nil, "Invalid extension accepted: \(invalid)")
        }
        let root = URL(fileURLWithPath: "/workspace")
        let first = root.appendingPathComponent("one/App.java")
        let second = root.appendingPathComponent("two/App.java")
        let results = [
            WorkspaceTextSearchResult(fileURL: first, line: 9, lineText: "late"),
            WorkspaceTextSearchResult(fileURL: second, line: 2, lineText: "other file"),
            WorkspaceTextSearchResult(fileURL: first, line: 3, lineText: "early")
        ]
        var expansion = WorkspaceTextSearchExpansion()
        let initiallyCollapsed = WorkspaceTextSearchPresentation(results: results, expansion: expansion)
        try expect(initiallyCollapsed.groups.count == 2 && initiallyCollapsed.visibleResults.isEmpty, "New searches did not start with every file collapsed")
        expansion.setAllExpanded(true)
        let expanded = WorkspaceTextSearchPresentation(results: results, expansion: expansion)
        try expect(expanded.groups.map(\.fileURL) == [first, second], "Same-name files merged or file order changed")
        try expect(expanded.groups[0].matches.map(\.line) == [3, 9], "Group lines were not sorted")
        try expect(expanded.visibleResults.map(\.lineText) == ["early", "late", "other file"], "Expanded navigation order is wrong")
        var selection = WorkspaceTextSearchSelection()
        selection.navigateFromKeyboard(to: 2, visibleResults: expanded.visibleResults)
        let originalScroll = selection.scrollRequest
        let selectedID = expanded.visibleResults[selection.index].id
        try expect(originalScroll?.resultID == selectedID, "Keyboard selection did not request scrolling")
        expansion.toggle(first.path)
        let collapsed = WorkspaceTextSearchPresentation(results: results, expansion: expansion)
        selection.reconcile(visibleResults: collapsed.visibleResults, preservingID: selectedID)
        try expect(selection.index == 0 && collapsed.visibleResults[selection.index].id == selectedID, "Folding an earlier file lost the selected match")
        try expect(selection.scrollRequest == originalScroll, "Folding an earlier file requested scrolling back to the old selection")
        try expect(collapsed.groups.count == 2 && collapsed.visibleResults == [results[1]], "Collapsed results remained keyboard targets")
        expansion.toggle(first.path)
        let reopened = WorkspaceTextSearchPresentation(results: results, expansion: expansion)
        selection.reconcile(visibleResults: reopened.visibleResults, preservingID: selectedID)
        try expect(selection.index == 2 && selection.scrollRequest == originalScroll, "Expanding an earlier file requested scrolling to the selected match")
        expansion.setAllExpanded(false)
        let allCollapsed = WorkspaceTextSearchPresentation(results: results, expansion: expansion)
        selection.reconcile(visibleResults: allCollapsed.visibleResults, preservingID: selectedID)
        try expect(allCollapsed.visibleResults.isEmpty, "All collapsed groups retained an open target")
        try expect(selection.index == 0 && selection.scrollRequest == originalScroll, "Collapse all scrolled to the old selection")
        let third = root.appendingPathComponent("new/Other.swift")
        let streamed = results + [WorkspaceTextSearchResult(fileURL: third, line: 1, lineText: "new file")]
        let collapsedStream = WorkspaceTextSearchPresentation(results: streamed, expansion: expansion)
        try expect(collapsedStream.visibleResults.isEmpty, "New partial-search files were not collapsed")
        expansion.toggle(first.path)
        let partialExpansion = WorkspaceTextSearchPresentation(results: streamed, expansion: expansion)
        try expect(partialExpansion.visibleResults.count == 2, "A streamed update lost the individually expanded file")
        expansion.setAllExpanded(true)
        let expandedStream = WorkspaceTextSearchPresentation(results: streamed, expansion: expansion)
        try expect(expandedStream.visibleResults.count == 4, "Expand all did not include new partial-search files")
        selection.navigateFromKeyboard(to: 1, visibleResults: expandedStream.visibleResults)
        try expect(selection.scrollRequest != originalScroll && selection.scrollRequest?.resultID == expandedStream.visibleResults[1].id, "Keyboard navigation after folding failed to issue a new scroll request")
        expansion = WorkspaceTextSearchExpansion()
        selection.reset()
        try expect(WorkspaceTextSearchPresentation(results: streamed, expansion: expansion).visibleResults.isEmpty && selection.scrollRequest == nil,
                   "A new query/filter retained expansion or an old scroll request")
        try expect(WorkspaceTextSearchFileFilter().contains(root.appendingPathComponent("Makefile")), "All types excludes extensionless files")
    }

    private static func verifySearchBeforeLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-TextSearch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ content: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        try write("many.txt", String(repeating: "needle\n", count: 350))
        try write("src/App.JAVA", "first\nneedle\nlast\nneedle")
        try write("src/config.xml", "needle")
        try write("custom/query.sql", "needle")
        try write("Makefile", "needle")
        try write("target/Generated.java", "needle")
        try write("nested/.git/HEAD", "ref: refs/heads/main")
        try write("nested/Other.java", "needle")
        try write("binary.java", "needle\u{0}binary")
        let service = FileSystemWorkspaceTextSearch()
        let scope = RepositoryFileScope(rootURL: root, excludesNestedRepositories: true)
        let filter = WorkspaceTextSearchFileFilter(extensions: ["java", "xml"])
        let batches = SearchBatchRecorder()
        let results = await service.search(in: root, query: "NEEDLE", limit: 3, scope: scope, fileFilter: filter) {
            batches.append($0)
        }
        try expect(results.count == 3, "Other file types consumed the matching-result limit")
        try expect(Set(results.map { $0.fileURL.pathExtension.lowercased() }) == ["java", "xml"], "Multi-type filter lost matches")
        try expect(results.filter { $0.fileURL.lastPathComponent == "App.JAVA" }.map(\.line) == [2, 4], "Case-insensitive extension matching lost line numbers")
        try expect(batches.values.last == results && batches.values.allSatisfy { $0.allSatisfy { filter.contains($0.fileURL) } }, "Partial results bypassed the type filter")
        let custom = await service.search(in: root, query: "needle", limit: 1, scope: scope,
                                         fileFilter: WorkspaceTextSearchFileFilter(extensions: ["sql"]), onUpdate: { _ in })
        try expect(custom.map { $0.fileURL.lastPathComponent } == ["query.sql"], "Custom type did not search beyond excluded matches")
        let missing = await service.search(in: root, query: "needle", limit: 3, scope: scope,
                                          fileFilter: WorkspaceTextSearchFileFilter(extensions: ["absent"]), onUpdate: { _ in })
        try expect(missing.isEmpty, "No matching types returned stale results")
        let all = await service.search(in: root, query: "needle", limit: 500, scope: scope, onUpdate: { _ in })
        try expect(all.count == 355 && all.contains { $0.fileURL.lastPathComponent == "Makefile" }, "Clearing the filter did not restore all types or preserve scope exclusions")
        let workspace = await service.search(in: root, query: "needle", limit: 10, scope: RepositoryFileScope(rootURL: root),
                                            fileFilter: WorkspaceTextSearchFileFilter(extensions: ["java"]), onUpdate: { _ in })
        try expect(workspace.count == 3, "Workspace scope lost nested-repository matches")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw SearchVerificationError(description: message) }
    }
}

private final class SearchBatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[WorkspaceTextSearchResult]] = []
    var values: [[WorkspaceTextSearchResult]] { lock.withLock { batches } }
    func append(_ results: [WorkspaceTextSearchResult]) { lock.withLock { batches.append(results) } }
}
