import Foundation

/// One ownership rule for browsing, recursive expansion, search and file events.
/// Workspace scopes may cross repositories; repository scopes stop at nested Git roots.
struct RepositoryFileScope: Hashable, Sendable {
    let rootURL: URL
    let excludesNestedRepositories: Bool
    let nestedRepositoryURLs: Set<URL>
    private let nestedRepositoryPaths: Set<String>

    init(rootURL: URL, excludesNestedRepositories: Bool = false, nestedRepositoryURLs: Set<URL> = []) {
        self.rootURL = rootURL.standardizedFileURL
        self.excludesNestedRepositories = excludesNestedRepositories
        let boundaries = excludesNestedRepositories ? nestedRepositoryURLs : []
        self.nestedRepositoryURLs = Set(boundaries.map(\.standardizedFileURL))
        self.nestedRepositoryPaths = Set(boundaries.map { $0.standardizedFileURL.path })
    }

    func contains(_ url: URL) -> Bool {
        let url = url.standardizedFileURL
        guard url.path == rootURL.path || url.path.hasPrefix(rootURL.path + "/") else { return false }
        guard excludesNestedRepositories, url.path != rootURL.path else { return true }
        var ancestor = url
        while ancestor.path != rootURL.path {
            if nestedRepositoryPaths.contains(ancestor.path) || Self.isGitRoot(ancestor) { return false }
            ancestor.deleteLastPathComponent()
        }
        return true
    }

    static func isGitRoot(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
    }

    static let skippedSearchDirectories: Set<String> = [
        ".git", ".gradle", ".idea", "build", "node_modules", "target", "dist", ".next"
    ]

    func skipsSearchDirectory(_ url: URL) -> Bool {
        Self.skippedSearchDirectories.contains(url.lastPathComponent)
            || url.lastPathComponent.hasPrefix(".")
            || ["app", "framework", "bundle", "xcodeproj"].contains(url.pathExtension.lowercased())
            || !contains(url)
    }
}
