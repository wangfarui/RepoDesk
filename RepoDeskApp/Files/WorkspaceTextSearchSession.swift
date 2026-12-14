import Foundation
import Observation

/// Window-lifetime search state. It is intentionally absent from persisted window preferences.
@MainActor
@Observable
final class WorkspaceTextSearchSession {
    var query = ""
    var fileFilter = WorkspaceTextSearchFileFilter()
    var selection = WorkspaceTextSearchSelection()
    var expansion = WorkspaceTextSearchExpansion()
    private(set) var viewport = WorkspaceTextSearchViewport()
    private(set) var scope: RepositoryFileScope?
    private var submittedQuery: String?
    private var submittedFilter = WorkspaceTextSearchFileFilter()

    @discardableResult
    func prepare(scope: RepositoryFileScope?) -> Bool {
        guard self.scope != scope else { return false }
        reset(scope: scope)
        return true
    }

    func reset(scope: RepositoryFileScope? = nil) {
        self.scope = scope
        query = ""
        fileFilter = WorkspaceTextSearchFileFilter()
        submittedQuery = nil
        submittedFilter = WorkspaceTextSearchFileFilter()
        resetPresentation()
    }

    @discardableResult
    func updateCriteria(query: String, fileFilter: WorkspaceTextSearchFileFilter) -> Bool {
        self.query = query
        self.fileFilter = fileFilter
        guard submittedQuery != query || submittedFilter != fileFilter else { return false }
        submittedQuery = query
        submittedFilter = fileFilter
        resetPresentation()
        return true
    }

    private func resetPresentation() {
        selection.reset()
        expansion = WorkspaceTextSearchExpansion()
        viewport = WorkspaceTextSearchViewport()
    }
}

/// Scroll updates do not invalidate the result list on every scroll-wheel event.
@MainActor
final class WorkspaceTextSearchViewport {
    var offset: CGFloat = 0
}
