import Foundation

struct WorkspaceTextSearchFileFilter: Equatable, Sendable {
    var extensions: Set<String> = []

    func contains(_ url: URL) -> Bool {
        extensions.isEmpty || extensions.contains(url.pathExtension.lowercased())
    }

    /// Accept .java, *.xml or bare extensions; reject path/glob expressions.
    static func parseExtensions(_ input: String) -> Set<String>? {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;，；、"))
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+_-"))
        var result: Set<String> = []
        for token in input.components(separatedBy: separators) where !token.isEmpty {
            var value = token.lowercased()
            if value.hasPrefix("*.") { value.removeFirst(2) }
            else if value.hasPrefix(".") { value.removeFirst() }
            guard !value.isEmpty, value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
            result.insert(value)
        }
        return result
    }
}

struct WorkspaceTextSearchFileGroup: Identifiable, Equatable {
    let fileURL: URL
    var matches: [WorkspaceTextSearchResult]
    var id: String { fileURL.standardizedFileURL.path }
}

struct WorkspaceTextSearchExpansion {
    private var expandsNewFiles = false
    private var exceptions: Set<String> = []

    func isExpanded(_ fileID: String) -> Bool {
        expandsNewFiles != exceptions.contains(fileID)
    }

    mutating func toggle(_ fileID: String) {
        if exceptions.contains(fileID) { exceptions.remove(fileID) }
        else { exceptions.insert(fileID) }
    }

    mutating func setAllExpanded(_ expanded: Bool) {
        expandsNewFiles = expanded
        exceptions = []
    }
}

struct WorkspaceTextSearchScrollRequest: Equatable {
    let id = UUID()
    let resultID: String
}

struct WorkspaceTextSearchSelection {
    var index = 0
    private(set) var scrollRequest: WorkspaceTextSearchScrollRequest?

    mutating func reset() { self = Self() }

    mutating func reconcile(visibleResults: [WorkspaceTextSearchResult], preservingID: String? = nil) {
        if let preservingID, let restored = visibleResults.firstIndex(where: { $0.id == preservingID }) {
            index = restored
        } else {
            index = min(max(index, 0), max(visibleResults.count - 1, 0))
        }
    }

    mutating func navigateFromKeyboard(to nextIndex: Int, visibleResults: [WorkspaceTextSearchResult]) {
        guard visibleResults.indices.contains(nextIndex), nextIndex != index else { return }
        index = nextIndex
        // Reindexing after folding only reconciles selection. Explicit navigation requests scrolling.
        scrollRequest = WorkspaceTextSearchScrollRequest(resultID: visibleResults[nextIndex].id)
    }
}

struct WorkspaceTextSearchPresentation {
    let groups: [WorkspaceTextSearchFileGroup]
    let visibleResults: [WorkspaceTextSearchResult]

    init(results: [WorkspaceTextSearchResult], expansion: WorkspaceTextSearchExpansion = WorkspaceTextSearchExpansion()) {
        var groups: [WorkspaceTextSearchFileGroup] = []
        var indices: [String: Int] = [:]
        for result in results {
            let key = result.fileURL.standardizedFileURL.path
            if let index = indices[key] {
                groups[index].matches.append(result)
            } else {
                indices[key] = groups.count
                groups.append(WorkspaceTextSearchFileGroup(fileURL: result.fileURL, matches: [result]))
            }
        }
        for index in groups.indices {
            groups[index].matches.sort { $0.line < $1.line }
        }
        self.groups = groups
        visibleResults = groups.filter { expansion.isExpanded($0.id) }.flatMap(\.matches)
    }
}
