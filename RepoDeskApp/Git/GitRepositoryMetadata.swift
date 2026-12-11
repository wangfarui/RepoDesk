import Foundation

enum GitRepositoryMetadata {
    static func directory(for repositoryURL: URL) -> URL {
        let dotGit = repositoryURL.appendingPathComponent(".git")
        if let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") {
            let path = text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
            return URL(fileURLWithPath: path, relativeTo: repositoryURL).standardizedFileURL
        }
        return dotGit
    }

    static func indexRevision(for repositoryURL: URL) -> String {
        let index = directory(for: repositoryURL).appendingPathComponent("index")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: index.path) else { return "missing" }
        return "\(attrs[.size] ?? 0):\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(attrs[.systemFileNumber] ?? 0)"
    }
}
