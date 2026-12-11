import Foundation

/// A bounded filename inventory. Contents stay on disk and text searches remain streaming.
/// Directory fingerprints validate persisted inventories after offline creates/renames/deletes.
actor WorkspaceFileIndex {
    static let shared = WorkspaceFileIndex()
    struct IndexedFile: Codable, Equatable, Sendable {
        let path: String
        let name: String
        let foldedName: String
        init(_ url: URL) {
            path = url.path
            name = url.lastPathComponent
            foldedName = name.lowercased()
        }
    }
    private struct DirectoryFingerprint: Codable, Equatable, Sendable {
        let modified: Date
        let inode: UInt64
    }

    private struct Inventory: Codable, Sendable {
        var filesByPath: [String: IndexedFile]
        var directories: [String: DirectoryFingerprint]
        var estimatedBytes: Int { filesByPath.values.reduce(0) { $0 + $1.path.utf8.count + $1.name.utf8.count * 2 + 128 } }
        private enum CodingKeys: String, CodingKey { case files, directories }
        init(filesByPath: [String: IndexedFile], directories: [String: DirectoryFingerprint]) {
            self.filesByPath = filesByPath
            self.directories = directories
        }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let files = try values.decode([IndexedFile].self, forKey: .files)
            filesByPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { _, new in new })
            directories = try values.decode([String: DirectoryFingerprint].self, forKey: .directories)
        }
        func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(Array(filesByPath.values), forKey: .files)
            try values.encode(directories, forKey: .directories)
        }
    }
    private struct Entry: Sendable {
        let generation: UUID
        let task: Task<Inventory, Never>
    }
    private var entries: [RepositoryFileScope: Entry] = [:]
    private var order: [RepositoryFileScope] = []
    private var costs: [RepositoryFileScope: Int] = [:]
    private let maximumBytes = 32 * 1_024 * 1_024

    func files(in scope: RepositoryFileScope) async -> [IndexedFile] {
        let entry: Entry
        if let cached = entries[scope] {
            entry = cached
        } else {
            entry = Entry(generation: UUID(), task: Task.detached(priority: .userInitiated) {
                if let saved = Self.restore(scope) { return saved }
                let inventory = Self.scan(scope)
                if !Task.isCancelled { Self.persist(inventory, scope: scope) }
                return inventory
            })
            entries[scope] = entry
        }
        order.removeAll { $0 == scope }
        order.append(scope)
        let inventory = await entry.task.value
        guard entries[scope]?.generation == entry.generation else {
            return await files(in: scope)
        }
        costs[scope] = inventory.estimatedBytes
        if inventory.estimatedBytes > maximumBytes {
            entries.removeValue(forKey: scope)
            order.removeAll { $0 == scope }
            costs.removeValue(forKey: scope)
        }
        // Four inventories at most; individual large inventories are not retained.
        while order.count > 4 || costs.values.reduce(0, +) > maximumBytes {
            let victim = order.removeFirst()
            costs.removeValue(forKey: victim)
            entries.removeValue(forKey: victim)?.task.cancel()
        }
        return Array(inventory.filesByPath.values)
    }

    func releaseUnusedResources() {
        // Cancelled inventories are never persisted as complete snapshots.
        for entry in entries.values { entry.task.cancel() }
        entries.removeAll()
        costs.removeAll()
        order.removeAll()
    }

    func invalidate(_ urls: [URL], fullRescan: Bool) {
        for scope in Array(entries.keys) {
            let normalizedURLs = urls.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent($0.lastPathComponent) }
            let changes = normalizedURLs.filter { scope.contains($0) }
            let knownRoots = Set(scope.nestedRepositoryURLs.map(\.path))
            let changedBoundary = scope.excludesNestedRepositories && normalizedURLs.contains {
                $0.path.hasPrefix(scope.rootURL.path + "/") && !knownRoots.contains($0.path)
                    && RepositoryFileScope.isGitRoot($0)
            }
            guard fullRescan || changedBoundary || !changes.isEmpty else { continue }
            guard !fullRescan, !changedBoundary, let old = entries[scope] else {
                entries.removeValue(forKey: scope)?.task.cancel()
                order.removeAll { $0 == scope }
                costs.removeValue(forKey: scope)
                try? FileManager.default.removeItem(at: Self.manifestURL(scope))
                continue
            }
            let task = Task.detached(priority: .utility) {
                var inventory = await old.task.value
                let directoryChanges = changes.filter { url in
                    inventory.directories[url.path] != nil
                        || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }
                var changedNames = Self.refreshDirectories(&inventory, roots: directoryChanges, scope: scope).namesChanged
                for url in changes {
                    guard !Task.isCancelled else { return inventory }
                    let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                    if values?.isDirectory == true { continue }
                    var parent = url.deletingLastPathComponent()
                    var excluded = url.lastPathComponent.hasPrefix(".")
                    while parent.path != scope.rootURL.path, parent.path.hasPrefix(scope.rootURL.path + "/") {
                        if scope.skipsSearchDirectory(parent) { excluded = true; break }
                        parent.deleteLastPathComponent()
                    }
                    if !excluded, FileManager.default.fileExists(atPath: url.path), values?.isRegularFile == true {
                        let file = IndexedFile(url)
                        if inventory.filesByPath[file.path] != file {
                            inventory.filesByPath[file.path] = file
                            changedNames = true
                        }
                    } else if inventory.filesByPath.removeValue(forKey: url.path) != nil {
                        changedNames = true
                    }
                    if !excluded, let fingerprint = Self.directoryFingerprint(url.deletingLastPathComponent()) {
                        inventory.directories[url.deletingLastPathComponent().path] = fingerprint
                    }
                }
                // A content-only save does not rewrite a potentially large manifest.
                if changedNames, !Task.isCancelled { Self.persist(inventory, scope: scope) }
                return inventory
            }
            entries[scope] = Entry(generation: UUID(), task: task)
        }
    }

    private static func directoryFingerprint(_ url: URL) -> DirectoryFingerprint? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return DirectoryFingerprint(modified: modified, inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
    }

    /// Directory/Git metadata events validate only the affected subtree. A commit
    /// that changed no filenames must not evict an entire workspace inventory.
    @discardableResult
    private static func refreshDirectories(_ inventory: inout Inventory, roots: [URL], scope: RepositoryFileScope) -> (namesChanged: Bool, metadataChanged: Bool) {
        var checks: [String] = []
        for path in Set(roots.map(\.path)).sorted(by: { $0.count < $1.count }) {
            if !checks.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { checks.append(path) }
        }
        var dirty: Set<String> = []
        for root in checks {
            guard !Task.isCancelled else { return (false, false) }
            if inventory.directories[root] == nil { dirty.insert(root) }
            for (path, fingerprint) in inventory.directories where path == root || path.hasPrefix(root + "/") {
                if directoryFingerprint(URL(fileURLWithPath: path)) != fingerprint { dirty.insert(path) }
            }
        }
        var dirtyRoots: [String] = []
        for path in dirty.sorted(by: { $0.count < $1.count }) {
            if !dirtyRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { dirtyRoots.append(path) }
        }
        var namesChanged = false
        for path in dirtyRoots {
            guard !Task.isCancelled else { return (false, false) }
            let previous = inventory.filesByPath.filter { $0.key == path || $0.key.hasPrefix(path + "/") }
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            var refreshed = Inventory(filesByPath: [:], directories: [:])
            if scope.contains(directory), directory.path == scope.rootURL.path || !scope.skipsSearchDirectory(directory) {
                refreshed = scan(scope, startingAt: directory)
            } else if RepositoryFileScope.isGitRoot(directory), let fingerprint = directoryFingerprint(directory) {
                refreshed.directories[path] = fingerprint
            }
            if previous != refreshed.filesByPath {
                inventory.filesByPath = inventory.filesByPath.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
                inventory.filesByPath.merge(refreshed.filesByPath) { _, new in new }
                namesChanged = true
            }
            inventory.directories = inventory.directories.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
            inventory.directories.merge(refreshed.directories) { _, new in new }
        }
        return (namesChanged, !dirtyRoots.isEmpty)
    }

    private static func scan(_ scope: RepositoryFileScope, startingAt root: URL? = nil) -> Inventory {
        let directory = root ?? scope.rootURL
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var result = Inventory(filesByPath: [:], directories: [:])
        if let fingerprint = directoryFingerprint(directory) { result.directories[directory.path] = fingerprint }
        guard let enumerator = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }) else { return result }
        for case let url as URL in enumerator {
            guard !Task.isCancelled else { break }
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            if values.isDirectory == true {
                if values.isSymbolicLink == true || scope.skipsSearchDirectory(url) {
                    if scope.excludesNestedRepositories, RepositoryFileScope.isGitRoot(url), let fingerprint = directoryFingerprint(url) {
                        result.directories[url.path] = fingerprint
                    }
                    enumerator.skipDescendants()
                } else if let fingerprint = directoryFingerprint(url) {
                    result.directories[url.path] = fingerprint
                }
            } else if values.isRegularFile == true, !url.lastPathComponent.hasPrefix(".") {
                let file = IndexedFile(url)
                result.filesByPath[file.path] = file
            }
        }
        return result
    }

    private static func manifestURL(_ scope: RepositoryFileScope) -> URL {
        let key = scope.rootURL.path + "|\(scope.excludesNestedRepositories)|"
            + scope.nestedRepositoryURLs.map(\.path).sorted().joined(separator: "|")
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RepoDesk/FileIndex-v1", isDirectory: true)
            .appendingPathComponent(String(hash, radix: 16) + ".json")
    }

    private static func restore(_ scope: RepositoryFileScope) -> Inventory? {
        let url = manifestURL(scope)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url), var inventory = try? JSONDecoder().decode(Inventory.self, from: data),
              !inventory.directories.isEmpty else { return nil }
        let changed = refreshDirectories(&inventory, roots: [scope.rootURL], scope: scope)
        guard !Task.isCancelled else { return nil }
        if changed.metadataChanged { persist(inventory, scope: scope) }
        else { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
        return inventory
    }

    private static func persist(_ inventory: Inventory, scope: RepositoryFileScope) {
        guard inventory.estimatedBytes <= 32 * 1_024 * 1_024 else { return }
        let url = manifestURL(scope)
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(inventory), data.count <= 32 * 1_024 * 1_024 {
            try? data.write(to: url, options: .atomic)
        }
        let siblings = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let oldest = siblings.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for stale in oldest.prefix(max(0, oldest.count - 4)) { try? FileManager.default.removeItem(at: stale) }
    }
}
