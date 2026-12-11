import Foundation

struct GitFileDiffCache {
    struct Key: Hashable, Sendable {
        let repositoryPath: String
        let selection: GitChangeSelection
        let ignoresWhitespace: Bool
        let revision: String
        let representsDirectory: Bool

        init(repositoryURL: URL, selection: GitChangeSelection, ignoresWhitespace: Bool) {
            repositoryPath = repositoryURL.standardizedFileURL.path
            representsDirectory = (try? FileManager.default.attributesOfItem(atPath:
                repositoryURL.appendingPathComponent(selection.path).path)[.type] as? FileAttributeType) == .typeDirectory
            self.selection = selection
            self.ignoresWhitespace = ignoresWhitespace
            var gitURL = repositoryURL.appendingPathComponent(".git")
            if let text = try? String(contentsOf: gitURL, encoding: .utf8), text.hasPrefix("gitdir:") {
                let path = text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
                gitURL = path.hasPrefix("/") ? URL(fileURLWithPath: path)
                    : repositoryURL.appendingPathComponent(path).standardizedFileURL
            }
            var commonURL = gitURL
            if let path = try? String(contentsOf: gitURL.appendingPathComponent("commondir"), encoding: .utf8) {
                commonURL = URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: gitURL).standardizedFileURL
            }
            let head = (try? String(contentsOf: gitURL.appendingPathComponent("HEAD"), encoding: .utf8)) ?? ""
            var revisions = [head, Self.fingerprint(gitURL.appendingPathComponent("index")),
                             Self.fingerprint(commonURL.appendingPathComponent("packed-refs"))]
            if head.hasPrefix("ref: ") {
                let ref = head.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                revisions.append(Self.fingerprint(commonURL.appendingPathComponent(ref)))
            }
            revisions.append(Self.fingerprint(repositoryURL.appendingPathComponent(selection.path)))
            if let original = selection.originalPath {
                revisions.append(Self.fingerprint(repositoryURL.appendingPathComponent(original)))
            }
            revision = revisions.joined(separator: "|")
        }

        private static func fingerprint(_ url: URL) -> String {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
            return "\(attrs[.size] ?? 0):\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(attrs[.systemFileNumber] ?? 0)"
        }
    }

    private var values: [Key: GitFileDiff] = [:]
    private var costs: [Key: Int] = [:]
    private var order: [Key] = []
    private var bytes = 0
    private let maximumBytes = 16 * 1_024 * 1_024

    mutating func value(for key: Key) -> GitFileDiff? {
        guard let value = values[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return value
    }

    mutating func insert(_ diff: GitFileDiff, for key: Key) {
        let cost = (diff.oldLines + diff.newLines).reduce(0) { $0 + $1.utf8.count + 32 }
            + diff.hunks.reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.text.utf8.count + 64 } }
        guard cost <= maximumBytes else { return }
        remove(key)
        while bytes + cost > maximumBytes || order.count >= 24 {
            guard let oldest = order.first else { break }
            remove(oldest)
        }
        values[key] = diff
        costs[key] = cost
        order.append(key)
        bytes += cost
    }

    mutating func invalidate(repositoryPaths: Set<String>? = nil) {
        for key in Array(values.keys) where repositoryPaths == nil || repositoryPaths!.contains(key.repositoryPath) {
            remove(key)
        }
    }

    private mutating func remove(_ key: Key) {
        values.removeValue(forKey: key)
        bytes -= costs.removeValue(forKey: key) ?? 0
        order.removeAll { $0 == key }
    }
}
