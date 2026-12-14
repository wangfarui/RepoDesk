import AppKit
import SwiftUI
@testable import RepoDesk

private actor RecordedTextSearch: WorkspaceTextSearching {
    private(set) var scopes: [RepositoryFileScope] = []
    func search(in workspaceURL: URL, query: String, limit: Int) async -> [WorkspaceTextSearchResult] { [] }
    func search(in workspaceURL: URL, query: String, limit: Int, scope: RepositoryFileScope,
                fileFilter: WorkspaceTextSearchFileFilter,
                onUpdate: @escaping @Sendable ([WorkspaceTextSearchResult]) -> Void) async -> [WorkspaceTextSearchResult] {
        scopes.append(scope)
        return await FileSystemWorkspaceTextSearch().search(in: workspaceURL, query: query, limit: limit,
            scope: scope, fileFilter: fileFilter, onUpdate: onUpdate)
    }
}

@main
@MainActor
enum VerifyWorkspaceTextSearchSession {
    static func main() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-SearchSession-\(UUID().uuidString)")
        let suite = "RepoDesk.SearchSession.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let repositories = [
            RegisteredRepository(displayName: "first", relativePath: "first", isPinned: false),
            RegisteredRepository(displayName: "second", relativePath: "second", isPinned: false)
        ]
        for repository in repositories {
            let directory = root.appendingPathComponent(repository.relativePath)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(".git"), withIntermediateDirectories: true)
            for index in 0..<10 {
                let text = (1...8).map { "needle file \(index) line \($0)" }.joined(separator: "\n")
                try text.write(to: directory.appendingPathComponent("File\(index).java"), atomically: true, encoding: .utf8)
            }
        }
        let provider = RecordedTextSearch()
        let state = AppState(workspace: WorkspaceSummary(url: root), repositories: repositories,
            selectedSection: .files,
            repositoryStore: UserDefaultsRepositoryStore(defaults: defaults),
            workspaceTextSearch: provider,
            windowStateStore: UserDefaultsWindowStateStore(defaults: defaults),
            appPreferencesStore: UserDefaultsAppPreferencesStore(defaults: defaults), restoresWorkspaceOnLaunch: false)
        state.setAutomaticallyRefreshesWorkspace(false)
        state.selectWorkspaceContext()
        let java = WorkspaceTextSearchFileFilter(extensions: ["java"])
        state.searchWorkspaceText(query: "needle", fileFilter: java)
        try await wait { !state.isSearchingText }
        try require(state.textSearchResults.count == 160, "Fixture search lost results")
        let originalResults = state.textSearchResults
        let session = state.textSearchSession
        let originalScope = session.scope
        session.expansion.setAllExpanded(true)
        let collapsedID = originalResults.last!.fileURL.standardizedFileURL.path
        session.expansion.toggle(collapsedID)
        session.selection.index = 8
        let selected = WorkspaceTextSearchPresentation(results: originalResults, expansion: session.expansion).visibleResults[8]

        var mounted: MountedSearch? = MountedSearch(state: state)
        try await settle(mounted!)
        let scroll = try mounted!.scrollView()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 420))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(mounted!)
        let offset = scroll.contentView.bounds.minY
        try require(offset > 400 && abs(session.viewport.offset - offset) < 0.5, "Scrolling did not record the exact viewport")

        state.openWorkspaceTextSearchResult(selected)
        guard let expectedRepositoryID = repositories.first(where: { repository in
            WorkspaceTreeRefreshPlanner.isSameOrDescendant(selected.fileURL.standardizedFileURL,
                of: state.repositoryURL(for: repository)!.standardizedFileURL)
        })?.id else { throw failure("Fixture result did not belong to a registered repository: \(selected.fileURL.path)") }
        try require(state.navigationContext == .repository(expectedRepositoryID), "Result jump did not exercise automatic repository navigation")
        mounted!.close()
        mounted = nil
        try await Task.sleep(for: .milliseconds(100))
        try require(session.scope == originalScope && session.query == "needle" && session.fileFilter == java
                    && state.textSearchResults == originalResults, "Jumping to a repository file erased or changed the workspace search")
        try require(session.selection.index == 8 && !session.expansion.isExpanded(collapsedID)
                    && abs(session.viewport.offset - offset) < 0.5, "Closing after the jump erased presentation state")

        mounted = MountedSearch(state: state)
        try await settle(mounted!)
        try require(abs(try mounted!.scrollView().contentView.bounds.minY - offset) < 0.5,
                    "Reopening scrolled to the selection instead of restoring the old viewport")
        try require(session.selection.index == 8 && !session.expansion.isExpanded(collapsedID), "Reopening reset the selection or folds")
        try require(await provider.scopes.count == 1, "Reopening unchanged search started another scan")
        mounted!.close()
        mounted = nil
        mounted = MountedSearch(state: state)
        try await settle(mounted!)
        try require(abs(try mounted!.scrollView().contentView.bounds.minY - offset) < 0.5
                    && state.textSearchResults == originalResults, "Closing without a jump lost the saved viewport/results")

        session.fileFilter = WorkspaceTextSearchFileFilter(extensions: ["xml"])
        state.searchWorkspaceText(query: session.query, fileFilter: session.fileFilter)
        try await wait { !state.isSearchingText }
        try await settle(mounted!)
        try require(state.textSearchResults.isEmpty && session.selection.index == 0 && session.viewport.offset == 0
                    && !session.expansion.isExpanded(selected.fileURL.path), "Editing types retained the old presentation")
        state.searchWorkspaceText(query: "changed", fileFilter: java)
        try await wait { !state.isSearchingText }
        state.searchWorkspaceText(query: "needle", fileFilter: java)
        try await wait { !state.isSearchingText }
        let requestedScopes = await provider.scopes
        try require(requestedScopes.count == 4 && requestedScopes.allSatisfy { $0 == originalScope },
                    "Automatic repository navigation silently changed the retained search scope or duplicated searches")
        try require(state.textSearchResults.count == 160 && !session.expansion.isExpanded(selected.fileURL.path),
                    "Editing the keyword failed to restore the default collapsed results")

        let currentRepositoryID = state.selectedRepositoryID!
        state.selectRepositoryContext(currentRepositoryID)
        try require(session.query.isEmpty && session.fileFilter.extensions.isEmpty && state.textSearchResults.isEmpty
                    && session.scope?.excludesNestedRepositories == true, "Explicitly selecting the current repository retained the prior workspace search")
        state.searchWorkspaceText(query: "needle", fileFilter: java)
        try await wait { !state.isSearchingText }
        try require(state.textSearchResults.count == 80, "New repository scope still searched the prior workspace")
        state.selectRepositoryContext(repositories.first { $0.id != currentRepositoryID }!.id)
        try require(session.query.isEmpty && state.textSearchResults.isEmpty && session.viewport.offset == 0,
                    "Switching repositories retained a stale search session")
        let scansBeforeClosing = await provider.scopes.count
        state.searchWorkspaceText(query: "needle", fileFilter: java)
        mounted!.close()
        mounted = nil
        try await wait { !state.isSearchingText }
        let scansAfterClosing = await provider.scopes.count
        try require(state.textSearchResults.count == 80 && scansAfterClosing == scansBeforeClosing + 1,
                    "Closing the sheet interrupted the pending search or duplicated its scan")
        mounted = MountedSearch(state: state)
        try await settle(mounted!)
        try require(await provider.scopes.count == scansBeforeClosing + 1, "Reopening a search completed while closed duplicated its scan")
        mounted!.close()
        mounted = nil
        print("Workspace text search session passed (real sheet recreation, exact viewport, selection/folds, cached/pending results, automatic jump scope, criteria resets, explicit scope changes)")
    }

    private static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw failure("Search did not settle")
    }

    private static func settle(_ mounted: MountedSearch) async throws {
        mounted.host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        mounted.host.layoutSubtreeIfNeeded()
    }

    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw failure(message) }
    }
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "WorkspaceTextSearchSession", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor
    private final class MountedSearch {
        let host: NSHostingView<FullTextSearchSheet>
        let window: NSWindow
        init(state: AppState) {
            host = NSHostingView(rootView: FullTextSearchSheet(appState: state))
            host.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.alphaValue = 0.01
            window.orderBack(nil)
        }
        func close() { window.contentView = nil; window.close() }
        func scrollView() throws -> NSScrollView {
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            guard let scroll = descendants(host).compactMap({ $0 as? NSScrollView }).first(where: {
                $0.identifier?.rawValue == "RepoDesk.FullTextSearch.Scroll"
            }) else { throw VerifyWorkspaceTextSearchSession.failure("Search viewport bridge was not attached") }
            return scroll
        }
    }
}
