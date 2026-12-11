import Foundation

protocol WorkspaceFileSearching: Sendable {
    func search(in workspaceURL: URL, query: String, limit: Int) async -> [WorkspaceFileEntry]
    func search(in workspaceURL: URL, query: String, limit: Int, scope: RepositoryFileScope) async -> [WorkspaceFileEntry]
}

extension WorkspaceFileSearching {
    func search(in workspaceURL: URL, query: String, limit: Int, scope: RepositoryFileScope) async -> [WorkspaceFileEntry] {
        await search(in: workspaceURL, query: query, limit: limit).filter { scope.contains($0.url) }
    }
}

struct FileSystemWorkspaceSearch: WorkspaceFileSearching {
    func search(in workspaceURL: URL, query: String, limit: Int = 100) async -> [WorkspaceFileEntry] {
        await search(in: workspaceURL, query: query, limit: limit, scope: RepositoryFileScope(rootURL: workspaceURL))
    }

    func search(in workspaceURL: URL, query: String, limit: Int, scope: RepositoryFileScope) async -> [WorkspaceFileEntry] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !normalizedQuery.isEmpty, limit > 0 else { return [] }
        let files = await WorkspaceFileIndex.shared.files(in: scope)
        guard !Task.isCancelled else { return [] }
        let characters = Array(normalizedQuery.lowercased())
        let worker = Task.detached(priority: .userInitiated) { () -> [WorkspaceFileEntry] in
            var matches: [(entry: WorkspaceFileEntry, score: Int)] = []
            var directoryOwnership: [String: Bool] = [:]
            for file in files {
                guard !Task.isCancelled else { return [] }
                guard let score = Self.fuzzyScore(query: characters, candidate: file.foldedName) else { continue }
                let url = URL(fileURLWithPath: file.path)
                let parent = url.deletingLastPathComponent()
                let owned = directoryOwnership[parent.path] ?? scope.contains(parent)
                directoryOwnership[parent.path] = owned
                guard owned else { continue }
                matches.append((WorkspaceFileEntry(url: url, name: file.name, isDirectory: false), score))
            }
            let ranked = try? matches.sorted {
                try Task.checkCancellation()
                if $0.score != $1.score { return $0.score > $1.score }
                let order = $0.entry.name.localizedStandardCompare($1.entry.name)
                return order == .orderedSame ? $0.entry.url.path < $1.entry.url.path : order == .orderedAscending
            }
            return (ranked ?? []).prefix(limit).map(\.entry)
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled { worker.cancel() }
            return await worker.value
        } onCancel: { worker.cancel() }
    }

    /// Returns a relevance score when every query character appears in order.
    /// Prefix and contiguous matches rank ahead of loose subsequence matches.
    private static func fuzzyScore(query: [Character], candidate: String) -> Int? {
        guard !query.isEmpty, !candidate.isEmpty else { return nil }

        var queryIndex = 0
        var previousMatchIndex: Int?
        var score = 0
        var matchedCount = 0
        for (candidateIndex, character) in candidate.enumerated() {
            guard queryIndex < query.count else { break }
            guard character == query[queryIndex] else { continue }

            matchedCount += 1
            score += 10
            if candidateIndex == queryIndex { score += 20 }
            if let previousMatchIndex, candidateIndex == previousMatchIndex + 1 { score += 8 }
            if candidateIndex == 0 { score += 15 }
            previousMatchIndex = candidateIndex
            queryIndex += 1
        }
        guard matchedCount == query.count else { return nil }
        return score - (candidate.count - query.count)
    }
}
