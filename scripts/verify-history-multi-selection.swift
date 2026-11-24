import AppKit
import Foundation
@testable import RepoDesk

private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
@MainActor
enum VerifyHistoryMultiSelection {
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func main() async throws {
        _ = NSApplication.shared
        var selection = HistoryCommitSelection()
        let visible = ["e", "d", "c", "b", "a"]
        selection.select("d", visibleHashes: visible, command: false, shift: false)
        selection.select("b", visibleHashes: visible, command: true, shift: false)
        try require(selection.hashes == ["d", "b"], "Command did not append a disjoint selection")
        selection.select("e", visibleHashes: visible, command: false, shift: true)
        try require(selection.hashes == ["b", "c", "d", "e"], "Shift did not select the inclusive range")
        selection.select("c", visibleHashes: visible, command: true, shift: false)
        try require(selection.hashes == ["b", "d", "e"], "Command did not deselect a selected row")
        selection.select("a", visibleHashes: visible, command: false, shift: false)
        try require(selection.hashes == ["a"], "Plain click did not restore single selection")
        selection.select("a", visibleHashes: visible, command: true, shift: false)
        try require(selection.hashes.isEmpty, "Command did not allow clearing the last row")
        selection.select("c", visibleHashes: visible, command: false, shift: true)
        try require(selection.hashes == ["a", "b", "c"], "Shift lost its deselected anchor")
        selection.select("missing", visibleHashes: visible, command: false, shift: false)
        try require(selection.hashes == ["a", "b", "c"], "An invisible row changed the selection")

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDesk-HistoryMulti-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let runner = SystemCommandRunner()
        func git(_ arguments: [String]) async throws -> String {
            let result = try await runner.run(CommandRequest(executableURL: URL(fileURLWithPath: "/usr/bin/git"),
                arguments: arguments, workingDirectoryURL: url,
                environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]))
            try require(result.terminationStatus == 0, "Git fixture failed: \(String(decoding: result.standardError, as: UTF8.self))")
            return String(decoding: result.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: url.appendingPathComponent(path)) }
        func commit(_ subject: String) async throws -> String {
            _ = try await git(["add", "--all"])
            _ = try await git(["commit", "-m", subject])
            return try await git(["rev-parse", "HEAD"])
        }
        _ = try await git(["init", "-b", "main"])
        _ = try await git(["config", "user.name", "History Test"])
        _ = try await git(["config", "user.email", "history@example.invalid"])
        try write("file.txt", "one\nkeep1\nkeep2\nmiddle\nkeep3\nkeep4\nlast\n")
        try write("source.txt", "source\n")
        try Data([0, 1, 2]).write(to: url.appendingPathComponent("binary.bin"))
        let root = try await commit("Root")
        _ = try await git(["mv", "source.txt", "moved.txt"])
        try write("file.txt", "selected A\nkeep1\nkeep2\nmiddle\nkeep3\nkeep4\nlast\n")
        try Data([0, 2, 3]).write(to: url.appendingPathComponent("binary.bin"))
        let a = try await commit("A")
        try write("file.txt", "selected A\nkeep1\nkeep2\nskipped B\nkeep3\nkeep4\nlast\n")
        try write("skipped.txt", "must not appear\n")
        let b = try await commit("B")
        try write("file.txt", "selected A\nkeep1\nkeep2\nskipped B\nkeep3\nkeep4\nselected C\n")
        try write("moved.txt", "selected rename edit\n")
        try Data([0, 3, 4]).write(to: url.appendingPathComponent("binary.bin"))
        let c = try await commit("C")
        let reader = SystemGitRepositoryReader()
        let comparer = GitHistorySelectionComparer(reader: reader)
        let changes = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [a, c])
        try require(changes.details.map { $0.summary.hash } == [a, c], "Selection was not ordered by ancestry")
        try require(!changes.files.contains { $0.path == "skipped.txt" }, "Skipped commit leaked into the file union")
        let file = changes.files.first { $0.path == "file.txt" }!
        let combined = try await comparer.compare(repositoryURL: url, changes: changes, file: file, ignoringWhitespace: false)
        try require(combined.combined?.newLines == ["selected A", "keep1", "keep2", "middle", "keep3", "keep4", "selected C"],
            "Non-contiguous replay included B or lost A/C")
        try require(combined.combined?.hunks.isEmpty == false, "Combined diff had no hunks")
        let renamed = changes.files.first { $0.path == "moved.txt" }!
        try require(renamed.originalPath == "source.txt" && changes.files.filter { $0.path == "moved.txt" }.count == 1,
            "Rename chain did not collapse into one file")
        let renameDiff = try await comparer.compare(repositoryURL: url, changes: changes, file: renamed, ignoringWhitespace: false)
        try require(renameDiff.combined?.oldLines == ["source"] && renameDiff.combined?.newLines == ["selected rename edit"],
            "Rename diff used the wrong historical paths")
        let binary = changes.files.first { $0.path == "binary.bin" }!
        let binaryDiff = try await comparer.compare(repositoryURL: url, changes: changes, file: binary, ignoringWhitespace: false)
        try require(binaryDiff.combined == nil && binaryDiff.entries.count == 2 && binaryDiff.explanation != nil,
            "Binary changes must remain individually inspectable")
        let rootChanges = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [a, root])
        let rootFile = rootChanges.files.first { $0.path == "file.txt" }!
        let rootDiff = try await comparer.compare(repositoryURL: url, changes: rootChanges, file: rootFile, ignoringWhitespace: false)
        try require(rootDiff.combined?.oldLines == [] && rootDiff.combined?.newLines.first == "selected A", "Root selection failed")

        // A later delta depends on B, which is deliberately not selected.
        try write("file.txt", "selected A\nkeep1\nkeep2\ndepends on B\nkeep3\nkeep4\nselected C\n")
        let d = try await commit("D")
        let dependent = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [d, a])
        let dependentDiff = try await comparer.compare(repositoryURL: url, changes: dependent,
            file: dependent.files.first { $0.path == "file.txt" }!, ignoringWhitespace: false)
        try require(dependentDiff.combined == nil && dependentDiff.entries.count == 2 && dependentDiff.explanation != nil,
            "Dependent skipped edits were silently fabricated")
        try require(dependentDiff.entries.map { $0.change.detail.summary.hash } == [a, d], "Fallback included unselected commits")
        try write("file.txt", "one\nkeep1\nkeep2\ndepends on B\nkeep3\nkeep4\nselected C\n")
        let e = try await commit("Revert A")
        let reverted = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [e, a])
        let revertedDiff = try await comparer.compare(repositoryURL: url, changes: reverted,
            file: reverted.files.first { $0.path == "file.txt" }!, ignoringWhitespace: false)
        try require(revertedDiff.combined?.hunks.isEmpty == true, "Selected edit plus selected revert did not cancel")

        let repository = RegisteredRepository(displayName: "fixture", relativePath: ".", isPinned: false)
        let state = AppState(workspace: WorkspaceSummary(url: url), repositories: [repository],
            selectedRepositoryID: repository.id, gitRepositoryReader: reader, restoresWorkspaceOnLaunch: false)
        state.commitHistory = try await reader.history(repositoryURL: url, limit: 50, skip: 0, revision: nil, author: nil)
        state.selectHistoryCommit(a)
        try await wait { !state.isLoadingCommit && !state.isLoadingCommitDiff }
        state.selectHistoryCommit(c, command: true)
        try await wait { !state.isLoadingCommit && !state.isLoadingCommitDiff }
        try require(state.selectedCommitHashes == [a, c] && state.selectedHistoryChanges?.files.contains(file) == true,
            "State did not publish the selected file union")
        state.selectCommitFile(file)
        try await wait { !state.isLoadingCommitDiff }
        try require(state.selectedHistoryFileDiff?.combined?.newLines.contains("skipped B") == false, "State showed skipped content")
        state.selectHistoryCommit(a, shift: true)
        try await wait { !state.isLoadingCommit && !state.isLoadingCommitDiff }
        try require(state.selectedCommitHashes == [a, b, c], "State Shift range did not use visible order")
        await state.loadHistory()
        try await wait { !state.isLoadingCommit && !state.isLoadingCommitDiff }
        try require(state.selectedCommitHashes == [a, b, c], "Refresh discarded the multi-selection")
        // Start a multi-selection load and immediately replace it with one commit.
        state.selectHistoryCommit(e, command: true)
        state.selectHistoryCommit(a)
        try await wait { !state.isLoadingCommit && !state.isLoadingCommitDiff }
        try require(state.selectedCommitHashes == [a] && state.selectedCommitDetail?.summary.hash == a
            && state.selectedHistoryChanges == nil && state.selectedHistoryFileDiff == nil, "Stale multi-selection overwrote a newer click")
        state.selectHistoryCommit(a, command: true)
        try require(state.selectedCommitHash == nil && state.selectedCommitDetail == nil, "Clearing selection retained stale details")

        _ = try await git(["rm", "moved.txt"])
        let deletion = try await commit("Delete moved")
        let deleted = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [deletion, c, a])
        let deletedFile = deleted.files.first { $0.path == "moved.txt" }!
        let deletedDiff = try await comparer.compare(repositoryURL: url, changes: deleted, file: deletedFile, ignoringWhitespace: false)
        try require(deletedFile.status == .deleted && deletedDiff.combined?.newLines == [], "Rename/modify/delete chain failed")
        _ = try await git(["checkout", "-b", "feature"])
        try write("merge-only.txt", "feature\n")
        _ = try await commit("Feature")
        _ = try await git(["checkout", "main"])
        try write("main-only.txt", "main\n")
        _ = try await commit("Main")
        _ = try await git(["merge", "--no-ff", "feature", "-m", "Merge"])
        let merge = try await git(["rev-parse", "HEAD"])
        let merged = try await reader.selectedHistoryChanges(repositoryURL: url, hashes: [merge, a])
        try require(merged.files.contains { $0.path == "merge-only.txt" } && !merged.files.contains { $0.path == "main-only.txt" },
            "Merge selection did not use its first-parent delta")
        let status = try await git(["status", "--porcelain"])
        try require(status.isEmpty, "History comparison changed the worktree or index")
        print("History multi-selection passed: Command/Shift, skipped commits, root, rename, binary, dependencies, revert, refresh, stale requests, deletion and merge")
    }

    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(message: "Timed out waiting for History selection")
    }
}
