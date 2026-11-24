import Foundation

struct HistoryCommitSelection: Equatable {
    var hashes: Set<String> = []
    var anchor: String?

    mutating func select(_ hash: String, visibleHashes: [String], command: Bool, shift: Bool) {
        guard visibleHashes.contains(hash) else { return }
        if shift, let anchor, let start = visibleHashes.firstIndex(of: anchor),
           let end = visibleHashes.firstIndex(of: hash) {
            let range = Set(visibleHashes[min(start, end)...max(start, end)])
            hashes = command ? hashes.union(range) : range
        } else if command {
            if !hashes.insert(hash).inserted { hashes.remove(hash) }
            anchor = hash
        } else {
            hashes = [hash]
            anchor = hash
        }
    }
}

struct GitHistorySelectedEntry: Equatable, Sendable, Identifiable {
    let detail: GitCommitDetail
    let file: GitCommitFile
    var id: String { "\(detail.summary.hash):\(file.path):\(file.originalPath ?? ""):\(file.status.rawValue)" }
}

struct GitHistorySelectedChanges: Equatable, Sendable {
    let details: [GitCommitDetail] // Oldest first, in topological order.
    let files: [GitCommitFile]
    let entriesByPath: [String: [GitHistorySelectedEntry]]

    init(details: [GitCommitDetail]) {
        self.details = details
        var entries: [String: [GitHistorySelectedEntry]] = [:]
        var originals: [String: String] = [:]
        for detail in details {
            for file in detail.files {
                if file.status == .renamed, let old = file.originalPath, old != file.path {
                    let previous = entries.removeValue(forKey: old) ?? []
                    entries[file.path, default: []].append(contentsOf: previous)
                    originals[file.path] = originals.removeValue(forKey: old) ?? old
                }
                entries[file.path, default: []].append(GitHistorySelectedEntry(detail: detail, file: file))
            }
        }
        entriesByPath = entries
        files = entries.keys.sorted().map { path in
            let changes = entries[path]!
            let first = changes.first!.file, last = changes.last!.file
            let original = originals[path] ?? first.originalPath
            let status: GitStatusCode
            if last.status == .deleted { status = .deleted }
            else if first.status == .added { status = .added }
            else if original != nil { status = first.status == .copied ? .copied : .renamed }
            else { status = changes.count == 1 ? first.status : .modified }
            return GitCommitFile(path: path, originalPath: original, status: status)
        }
    }
}

struct GitHistorySelectedFileDiff: Equatable, Sendable {
    struct Entry: Equatable, Sendable, Identifiable {
        let change: GitHistorySelectedEntry
        let diff: GitFileDiff
        var id: String { change.id }
    }
    let combined: GitFileDiff?
    let entries: [Entry]
    let explanation: String?
}

/// Replays only selected deltas into an in-memory result. No index or worktree writes.
struct GitHistorySelectionComparer: Sendable {
    let reader: any GitRepositoryReading
    var runner: any CommandRunning = SystemCommandRunner()

    func compare(repositoryURL: URL, changes: GitHistorySelectedChanges, file: GitCommitFile,
                 ignoringWhitespace: Bool) async throws -> GitHistorySelectedFileDiff {
        var entries: [GitHistorySelectedFileDiff.Entry] = []
        for change in changes.entriesByPath[file.path] ?? [] {
            try Task.checkCancellation()
            let diff = try await reader.fileDiff(repositoryURL: repositoryURL,
                target: .revisionRange(base: change.detail.parentHashes.first,
                    head: change.detail.summary.hash, file: change.file, exactFileVersions: true),
                ignoringWhitespace: false)
            entries.append(.init(change: change, diff: diff))
        }
        guard let first = entries.first else {
            return .init(combined: nil, entries: [], explanation: nil)
        }
        if entries.count == 1 && !ignoringWhitespace {
            return .init(combined: first.diff, entries: entries, explanation: nil)
        }
        if entries.contains(where: { $0.diff.isBinary }) {
            return try await separate(entries, repositoryURL: repositoryURL, ignoringWhitespace: ignoringWhitespace,
                explanation: "二进制文件按所选提交逐次查看。")
        }
        // Exact versions carry full contents. Retain a bounded replay cost for large files.
        guard entries.allSatisfy({ $0.diff.oldLines.count + $0.diff.newLines.count <= 30_000
            && $0.diff.oldLines.reduce(0, { $0 + $1.utf8.count }) + $0.diff.newLines.reduce(0, { $0 + $1.utf8.count }) <= 2_000_000 }) else {
            return try await separate(entries, repositoryURL: repositoryURL, ignoringWhitespace: ignoringWhitespace,
                explanation: "大文件按所选提交逐次查看。")
        }
        func text(_ lines: [String]) -> String { lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n" }
        let baseline = text(first.diff.oldLines)
        var result = text(first.diff.newLines)
        for entry in entries.dropFirst() {
            try Task.checkCancellation()
            let parent = text(entry.diff.oldLines), next = text(entry.diff.newLines)
            if result == parent { result = next; continue }
            // The reverse delta (parent -> accumulated selection) removes skipped changes.
            var document = GitThreeWayMergeDocument(base: parent, ours: result, theirs: next)
            document.resolveSimpleConflicts()
            guard document.changes.allSatisfy(\.isResolved) else {
                return try await separate(entries, repositoryURL: repositoryURL, ignoringWhitespace: ignoringWhitespace,
                    explanation: "所选改动存在内容依赖，无法排除未选提交后直接合成。请在此切换查看各次改动。")
            }
            result = document.result
        }
        let diff = try await makeDiff(file: file, before: baseline, after: result,
            ignoringWhitespace: ignoringWhitespace)
        return .init(combined: diff, entries: entries, explanation: nil)
    }

    private func separate(_ entries: [GitHistorySelectedFileDiff.Entry], repositoryURL: URL,
                          ignoringWhitespace: Bool, explanation: String) async throws -> GitHistorySelectedFileDiff {
        guard ignoringWhitespace else { return .init(combined: nil, entries: entries, explanation: explanation) }
        var displayed: [GitHistorySelectedFileDiff.Entry] = []
        for entry in entries {
            try Task.checkCancellation()
            let change = entry.change
            let diff = try await reader.fileDiff(repositoryURL: repositoryURL,
                target: .revisionRange(base: change.detail.parentHashes.first, head: change.detail.summary.hash,
                    file: change.file, exactFileVersions: true), ignoringWhitespace: true)
            displayed.append(.init(change: change, diff: diff))
        }
        return .init(combined: nil, entries: displayed, explanation: explanation)
    }

    private func makeDiff(file: GitCommitFile, before: String, after: String,
                          ignoringWhitespace: Bool) async throws -> GitFileDiff {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-History-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = directory.appendingPathComponent("before"), new = directory.appendingPathComponent("after")
        try Data(before.utf8).write(to: old)
        try Data(after.utf8).write(to: new)
        var arguments = ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color", "--unified=3"]
        if ignoringWhitespace { arguments.append("--ignore-all-space") }
        arguments.append(contentsOf: ["--", old.path, new.path])
        let output = try await runner.run(CommandRequest(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: arguments, workingDirectoryURL: directory, environment: nil))
        guard output.terminationStatus == 0 || output.terminationStatus == 1 else {
            throw GitRepositoryError.commandFailed(arguments: arguments,
                message: String(decoding: output.standardError, as: UTF8.self))
        }
        // Diff sources are normalized display lines; preserve empty files versus blank lines.
        return GitFileDiff(path: file.path, originalPath: file.originalPath,
            oldLabel: "所选改动之前", newLabel: "所选改动合并结果",
            oldLines: GitDiffParser.lines(from: Data(before.utf8)),
            newLines: GitDiffParser.lines(from: Data(after.utf8)),
            hunks: GitDiffParser.parseHunks(String(decoding: output.standardOutput, as: UTF8.self)), isBinary: false)
    }
}
