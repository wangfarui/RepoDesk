import Foundation
@testable import RepoDesk

private struct IsolationVerificationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
@MainActor
enum VerifyGitRepositoryIsolation {
    static func main() async throws {
        if CommandLine.arguments.contains("--merge-session-workspace-only") {
            try await verifyMergeSessionWorkspaceOwnership(fails: false)
            print("Git merge-session workspace ownership verification passed")
            return
        }
        if CommandLine.arguments.contains("--merge-session-workspace-error-only") {
            try await verifyMergeSessionWorkspaceOwnership(fails: true)
            print("Git merge-session workspace error ownership verification passed")
            return
        }
        if CommandLine.arguments.contains("--branch-file-refresh-only") {
            try await verifyBranchFileRefresh()
            print("Git branch file refresh verification passed")
            return
        }
        try await verifyBranchFileRefresh()
        try await verifyRemoteConcurrency(kind: .fetch)
        try await verifyRemoteConcurrency(kind: .push)
        try await verifyBackgroundFailureAndRetry()
        try await verifyCommitConcurrency()
        try await verifyBranchCompletionOwnership()
        try await verifyConflictOwnership()
        try await verifyWorkspaceTargetIsolation()
        try await verifyStashIsolation()
        try await verifySuccessfulBranchRefreshOwnership()
        try await verifyMergeCompletionOwnership()
        try await verifyWorkspaceMergeTargetOwnership()
        try await verifyWorkspaceCommitTargetMetadata()
        try await verifyMergeSessionWorkspaceOwnership(fails: false)
        try await verifyMergeSessionWorkspaceOwnership(fails: true)
        print("Git repository isolation verification passed (Fetch/Push concurrency, same-repository exclusion, background completion/failure, retry, Commit, branches, conflicts, Workspace scopes/rollback, Stash/Unstash/DropStash, merge completion)")
    }

    private static func verifyRemoteConcurrency(kind: GitRemoteOperationKind) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = fixture.key(kind == .fetch ? "fetch" : "push", repository: fixture.a)
        await fixture.operatorState.hold(key)
        let task = Task { await fixture.state.performGitRemoteOperation(kind) }
        await fixture.operatorState.waitForStart(key)
        try require(fixture.state.gitRemoteOperationState.isRunning, "A did not publish its running operation.")
        try require(fixture.state.isGitWriteOperationRunning, "A must exclude concurrent writes to itself.")
        await fixture.state.performGitRemoteOperation(.pull)
        try require(await fixture.operatorState.count(fixture.key("pull", repository: fixture.a)) == 0,
                    "A accepted a second write while busy.")

        fixture.state.selectRepositoryContext(fixture.b.id)
        try require(fixture.state.gitRemoteOperationState == .idle, "B displayed A's running operation.")
        try require(!fixture.state.isGitWriteOperationRunning, "A blocked Git operations in B.")
        await fixture.state.performGitRemoteOperation(.pull)
        let bState = fixture.state.gitRemoteOperationState
        guard case .succeeded(let bResult) = bState else {
            throw IsolationVerificationError(message: "B could not complete Pull while A remained in the background.")
        }
        try require(bResult.context.repositoryID == fixture.b.id && bResult.context.kind == .pull,
                    "B's Pull result belongs to the wrong repository or operation.")
        await fixture.operatorState.finish(key)
        await task.value
        try require(fixture.state.gitRemoteOperationState == bState, "A's completion replaced B's result.")
        try require(fixture.state.repositorySnapshots[fixture.b.id]?.branch == "branch-b", "A refreshed its snapshot into B.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        guard case .succeeded(let result) = fixture.state.gitRemoteOperationState else {
            throw IsolationVerificationError(message: "Returning to A lost its completed operation.")
        }
        try require(result.context.repositoryID == fixture.a.id && result.context.kind == kind,
                    "A displayed the wrong operation after returning.")
        try require(!fixture.state.isGitWriteOperationRunning, "Completed A remained busy.")
    }

    private static func verifyBackgroundFailureAndRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = fixture.key("fetch", repository: fixture.a)
        await fixture.operatorState.hold(key)
        await fixture.operatorState.failNext(key)
        let task = Task { await fixture.state.performGitRemoteOperation(.fetch) }
        await fixture.operatorState.waitForStart(key)
        fixture.state.selectRepositoryContext(fixture.b.id)
        await fixture.state.performGitRemoteOperation(.fetch)
        let bState = fixture.state.gitRemoteOperationState
        await fixture.operatorState.finish(key)
        await task.value
        try require(fixture.state.gitRemoteOperationState == bState, "A's background failure replaced B's result.")
        try require(fixture.state.branchOperationErrorMessage == nil, "A's background failure opened B's error UI.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        guard case .failed(let context, _) = fixture.state.gitRemoteOperationState else {
            throw IsolationVerificationError(message: "Returning to A lost its failure.")
        }
        try require(context.repositoryID == fixture.a.id, "Failure belongs to the wrong repository.")
        await fixture.state.retryGitRemoteOperation()
        try require(await fixture.operatorState.count(key) == 2, "Retry did not execute against A.")
        try require(await fixture.operatorState.count(fixture.key("fetch", repository: fixture.b)) == 1,
                    "Retry accidentally executed against B.")
        guard case .succeeded(let result) = fixture.state.gitRemoteOperationState else {
            throw IsolationVerificationError(message: "A's retry did not succeed.")
        }
        try require(result.context.repositoryID == fixture.a.id, "Retry result belongs to the wrong repository.")
    }

    private static func verifyCommitConcurrency() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let createKey = fixture.key("commit", repository: fixture.a)
        let pushKey = fixture.key("push", repository: fixture.a)
        await fixture.operatorState.hold(createKey)
        await fixture.operatorState.hold(pushKey)
        fixture.state.updateChangesCommitMessage("Commit A")
        let task = Task { await fixture.state.commitChanges(andPush: true) }
        await fixture.operatorState.waitForStart(createKey)
        try require(fixture.state.commitExecutionState.isRunning, "A did not publish its running Commit.")
        await fixture.state.commitChanges(andPush: false)
        try require(await fixture.operatorState.count(createKey) == 1, "A accepted a duplicate Commit while busy.")
        fixture.state.selectRepositoryContext(fixture.b.id)
        try require(fixture.state.commitExecutionState == .idle, "B displayed A's running Commit.")
        try require(!fixture.state.isGitWriteOperationRunning, "A's Commit blocked B.")
        fixture.state.updateChangesCommitMessage("Commit B")
        await fixture.state.commitChanges(andPush: false)
        let bState = fixture.state.commitExecutionState
        guard case .succeeded(let bResult) = bState else {
            throw IsolationVerificationError(message: "B could not Commit while A's Commit was suspended.")
        }
        try require(bResult.context.repositoryID == fixture.b.id, "B's Commit result has the wrong repository.")
        await fixture.operatorState.finish(createKey)
        await fixture.operatorState.waitForStart(pushKey)
        try require(fixture.state.commitExecutionState == bState, "A's Commit-to-Push transition replaced B's result.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        guard case .pushing(let context, _) = fixture.state.commitExecutionState else {
            throw IsolationVerificationError(message: "A's background Commit did not continue to Push.")
        }
        try require(context.repositoryID == fixture.a.id, "Background Push belongs to the wrong repository.")
        fixture.state.selectRepositoryContext(fixture.b.id)
        await fixture.operatorState.finish(pushKey)
        await task.value
        try require(fixture.state.commitExecutionState == bState, "A's Commit completion replaced B's result.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        guard case .succeeded(let aResult) = fixture.state.commitExecutionState else {
            throw IsolationVerificationError(message: "Returning to A lost its completed Commit and Push.")
        }
        try require(aResult.wasPushed && aResult.commitHash == "commit-a", "A's Commit result lost its hash or Push result.")
        try require(fixture.state.changesCommitMessage.isEmpty, "A's completed Commit did not clear its own draft.")
    }

    private static func verifyBranchCompletionOwnership() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let branch = GitBranch(name: "feature", hash: "feature-hash", upstream: nil, isRemote: false, isCurrent: false)
        let switchKey = fixture.key("switch", repository: fixture.a)
        await fixture.operatorState.hold(switchKey)
        await fixture.operatorState.failNext(switchKey)
        let switchTask = Task { await fixture.state.switchBranch(branch) }
        await fixture.operatorState.waitForStart(switchKey)
        fixture.state.selectRepositoryContext(fixture.b.id)
        try require(!fixture.state.isGitWriteOperationRunning, "A's branch checkout blocked B.")
        await fixture.state.renameBranch(branch, to: "renamed-b")
        await fixture.operatorState.finish(switchKey)
        _ = await switchTask.value
        try require(fixture.state.branchSwitchErrorMessage == nil, "A's checkout error appeared in B.")
        try require(fixture.state.branchOperationErrorMessage == nil, "A's checkout error contaminated B's operation error.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        try require(fixture.state.branchSwitchErrorMessage != nil, "Returning to A lost its checkout error.")

        let renameKey = fixture.key("rename", repository: fixture.a)
        await fixture.operatorState.hold(renameKey)
        await fixture.operatorState.failNext(renameKey)
        let renameTask = Task { await fixture.state.renameBranch(branch, to: "renamed-a") }
        await fixture.operatorState.waitForStart(renameKey)
        fixture.state.selectRepositoryContext(fixture.b.id)
        let bMessage = fixture.state.branchOperationStatusMessage
        await fixture.operatorState.finish(renameKey)
        await renameTask.value
        try require(fixture.state.branchOperationErrorMessage == nil, "A's rename error appeared in B.")
        try require(fixture.state.branchOperationStatusMessage == bMessage, "A's rename completion changed B's status.")
        fixture.state.selectRepositoryContext(fixture.a.id)
        try require(fixture.state.branchOperationErrorMessage != nil, "Returning to A lost its rename error.")
        try require(!fixture.state.isGitWriteOperationRunning, "A's failed branch operation remained busy.")
        _ = await fixture.state.switchBranch(branch)
        try require(fixture.state.branchOperationErrorMessage == nil, "A's newer checkout retained its old rename failure.")
        await fixture.state.renameBranch(branch, to: "renamed-a")
        try require(fixture.state.branchOperationErrorMessage == nil, "Retrying A's rename did not clear its error.")
    }

    private static func verifyConflictOwnership() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = fixture.key("pull", repository: fixture.a)
        await fixture.operatorState.hold(key)
        await fixture.operatorState.failNext(key)
        await fixture.operatorState.setConflictRepository("a")
        let task = Task { await fixture.state.performGitRemoteOperation(.pull) }
        await fixture.operatorState.waitForStart(key)
        fixture.state.selectRepositoryContext(fixture.b.id)
        await fixture.operatorState.finish(key)
        await task.value
        try require(fixture.state.gitRemoteOperationState == .idle, "A's background conflict appeared in B.")
        try require(fixture.state.conflictFiles.isEmpty && fixture.state.mergeSourceBranch == nil,
                    "A's conflict files appeared in B.")
        try require(!fixture.state.isGitWriteOperationRunning, "A's conflict blocked B.")
        await fixture.state.performGitRemoteOperation(.fetch)
        fixture.state.selectRepositoryContext(fixture.a.id)
        guard case .requiresConflictResolution(let context, let count) = fixture.state.gitRemoteOperationState else {
            throw IsolationVerificationError(message: "Returning to A lost its conflict state.")
        }
        try require(context.repositoryID == fixture.a.id && count == 1, "Conflict result belongs to the wrong repository.")
        try require(fixture.state.conflictFiles.map(\.path) == ["Conflict.swift"], "Returning to A lost its conflict files.")
        try require(fixture.state.isGitWriteOperationRunning, "A's unresolved conflict no longer excludes conflicting writes.")
        await fixture.state.performGitRemoteOperation(.fetch)
        try require(await fixture.operatorState.count(fixture.key("fetch", repository: fixture.a)) == 0,
                    "A accepted a Git operation with an unresolved conflict.")
    }

    private static func verifyWorkspaceTargetIsolation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let key = fixture.key("fetch", repository: fixture.a)
        await fixture.operatorState.hold(key)
        let task = Task { await fixture.state.performGitRemoteOperation(.fetch) }
        await fixture.operatorState.waitForStart(key)
        fixture.state.selectWorkspaceContext()
        try require(fixture.state.isGitWriteOperationRunning(repositoryID: fixture.a.id), "Workspace lost A's write exclusion.")
        try require(!fixture.state.isGitWriteOperationRunning(repositoryID: fixture.b.id), "Workspace disabled B because A was busy.")
        let selections = [GitChangeSelection(path: "Changed.swift", kind: .changes)]
        await fixture.state.rollbackChanges(selections, repositoryID: fixture.a.id)
        try require(await fixture.operatorState.count(fixture.key("rollback", repository: fixture.a)) == 0,
                    "Workspace rollback ignored its target A's running operation.")
        await fixture.state.rollbackChanges(selections, repositoryID: fixture.b.id)
        try require(await fixture.operatorState.count(fixture.key("rollback", repository: fixture.b)) == 1,
                    "Workspace All could not roll back B while A was busy.")
        fixture.state.selectChangesRepositoryScope(fixture.b.id)
        let bResult = fixture.state.gitRemoteOperationState
        try require(bResult.context?.repositoryID == fixture.b.id && bResult.context?.kind == .rollback,
                    "Workspace B scope lost B's rollback result.")
        fixture.state.selectChangesRepositoryScope(fixture.a.id)
        try require(fixture.state.gitRemoteOperationState.isRunning && fixture.state.gitRemoteOperationState.context?.repositoryID == fixture.a.id,
                    "Workspace A scope did not restore A's running operation.")
        fixture.state.selectChangesRepositoryScope(fixture.b.id)
        await fixture.operatorState.finish(key)
        await task.value
        try require(fixture.state.gitRemoteOperationState == bResult, "A's background completion overwrote Workspace B's result.")
        fixture.state.selectChangesRepositoryScope(fixture.a.id)
        guard case .succeeded(let result) = fixture.state.gitRemoteOperationState else {
            throw IsolationVerificationError(message: "Workspace A scope lost A's completed Fetch.")
        }
        try require(result.context.repositoryID == fixture.a.id, "Workspace A scope displayed another repository's result.")
        try require(!fixture.state.isGitWriteOperationRunning(repositoryID: fixture.a.id), "Workspace A remained busy after completion.")
    }

    private static func verifyStashIsolation() async throws {
        for kind in [GitRemoteOperationKind.stash, .unstash, .dropStash] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let operationName: String
            switch kind {
            case .stash: operationName = "stash"
            case .unstash: operationName = "unstash"
            default: operationName = "drop-stash"
            }
            let key = fixture.key(operationName, repository: fixture.a)
            await fixture.operatorState.hold(key)
            let stash = GitStash(reference: "stash@{0}", message: "A stash", hash: "stash-a")
            let task = Task {
                switch kind {
                case .stash: await fixture.state.stashChanges(message: "A stash")
                case .unstash: await fixture.state.unstashChanges(stash)
                default: await fixture.state.dropStash(stash)
                }
            }
            await fixture.operatorState.waitForStart(key)
            fixture.state.selectRepositoryContext(fixture.b.id)
            try require(!fixture.state.isGitWriteOperationRunning, "A's \(operationName) blocked B.")
            await fixture.state.performGitRemoteOperation(.fetch)
            let bState = fixture.state.gitRemoteOperationState
            await fixture.operatorState.finish(key)
            await task.value
            try require(fixture.state.gitRemoteOperationState == bState, "A's \(operationName) replaced B's result.")
            try require(!fixture.state.gitStashes.contains(where: { $0.hash == "stash-a" }), "A's stash list appeared in B.")
            fixture.state.selectRepositoryContext(fixture.a.id)
            guard case .succeeded(let result) = fixture.state.gitRemoteOperationState else {
                throw IsolationVerificationError(message: "Returning to A lost its \(operationName) result.")
            }
            try require(result.context.kind == kind && result.context.repositoryID == fixture.a.id,
                        "A displayed the wrong \(operationName) result.")
        }
    }

    private static func verifySuccessfulBranchRefreshOwnership() async throws {
        for operation in ["rename", "merge"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let key = fixture.key(operation, repository: fixture.a)
            await fixture.operatorState.hold(key)
            let branch = GitBranch(name: "feature", hash: "feature-hash", upstream: nil, isRemote: false, isCurrent: false)
            let task = Task {
                if operation == "rename" { await fixture.state.renameBranch(branch, to: "renamed-a") }
                else { await fixture.state.mergeBranch(branch) }
            }
            await fixture.operatorState.waitForStart(key)
            fixture.state.selectRepositoryContext(fixture.b.id)
            await fixture.state.performGitRemoteOperation(.fetch)
            let bResult = fixture.state.gitRemoteOperationState
            let bReadsBefore = await fixture.reads.count(repository: "b")
            let aReadsBefore = await fixture.reads.count(repository: "a")
            await fixture.operatorState.finish(key)
            await task.value
            try require(fixture.state.gitRemoteOperationState == bResult, "A's successful \(operation) changed B's Git result.")
            try require(fixture.state.branchOperationStatusMessage == nil, "A's \(operation) success message appeared in B.")
            try require(await fixture.reads.count(repository: "b") == bReadsBefore, "A's \(operation) completion refreshed B.")
            try require(await fixture.reads.count(repository: "a") > aReadsBefore, "A's \(operation) completion did not refresh A.")
            fixture.state.selectRepositoryContext(fixture.a.id)
            try require(fixture.state.branchOperationErrorMessage == nil && !fixture.state.isGitWriteOperationRunning,
                        "A's successful \(operation) did not leave A ready for another operation.")
            if operation == "merge" {
                try require(fixture.state.branchOperationStatusMessage != nil, "Returning to A lost its Merge success message.")
            }
        }
    }

    private static func verifyMergeCompletionOwnership() async throws {
        for operation in ["abort", "continue"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let key = fixture.key(operation, repository: fixture.a)
            let aConflict = GitConflictFile(path: "Conflict-A.swift", ours: "a", theirs: "a2", result: "a", isResolved: false)
            let bConflict = GitConflictFile(path: "Conflict-B.swift", ours: "b", theirs: "b2", result: "b", isResolved: false)
            fixture.state.mergeSourceBranch = "feature-a"
            if operation == "abort" { fixture.state.conflictFiles = [aConflict] }
            await fixture.operatorState.hold(key)
            let task = Task {
                if operation == "abort" { await fixture.state.abortMerge() }
                else { await fixture.state.continueMerge() }
            }
            await fixture.operatorState.waitForStart(key)
            fixture.state.selectRepositoryContext(fixture.b.id)
            fixture.state.mergeSourceBranch = "feature-b"
            fixture.state.conflictFiles = [bConflict]
            await fixture.operatorState.finish(key)
            await task.value
            try require(fixture.state.mergeSourceBranch == "feature-b" && fixture.state.conflictFiles == [bConflict],
                        "A's \(operation) completion cleared B's merge session.")
            try require(fixture.state.branchOperationStatusMessage == nil, "A's \(operation) status appeared in B.")
            fixture.state.selectRepositoryContext(fixture.a.id)
            try require(fixture.state.mergeSourceBranch == nil && fixture.state.conflictFiles.isEmpty,
                        "A's \(operation) completion did not clear A's merge session.")
        }
    }

    private static func verifyWorkspaceMergeTargetOwnership() async throws {
        for operation in ["abort", "continue"] {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let aConflict = GitConflictFile(path: "Conflict-A.swift", ours: "a", theirs: "a2", result: "a", isResolved: false)
            let bConflict = GitConflictFile(path: "Conflict-B.swift", ours: "b", theirs: "b2", result: "b", isResolved: false)
            fixture.state.mergeSourceBranch = "feature-a"
            if operation == "abort" { fixture.state.conflictFiles = [aConflict] }
            fixture.state.selectRepositoryContext(fixture.b.id)
            fixture.state.mergeSourceBranch = "feature-b"
            fixture.state.conflictFiles = [bConflict]
            fixture.state.selectWorkspaceContext()
            fixture.state.selectChangesRepositoryScope(fixture.a.id)
            try require(fixture.state.selectedRepositoryID == fixture.b.id,
                        "Workspace \(operation) fixture did not retain B as the last selected repository.")
            if operation == "abort" { await fixture.state.abortMerge() }
            else { await fixture.state.continueMerge() }
            try require(await fixture.operatorState.count(fixture.key(operation, repository: fixture.a)) == 1,
                        "Workspace scope A did not execute \(operation) against A.")
            try require(await fixture.operatorState.count(fixture.key(operation, repository: fixture.b)) == 0,
                        "Workspace scope A executed \(operation) against the last selected repository B.")
            try require(fixture.state.mergeSourceBranch == nil && fixture.state.conflictFiles.isEmpty,
                        "Workspace \(operation) did not clear A's completed merge session.")
            fixture.state.selectChangesRepositoryScope(fixture.b.id)
            try require(fixture.state.mergeSourceBranch == "feature-b" && fixture.state.conflictFiles == [bConflict],
                        "Workspace \(operation) changed B's unrelated merge session.")
        }
    }

    private static func verifyWorkspaceCommitTargetMetadata() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.state.selectRepositoryContext(fixture.b.id)
        fixture.state.branches = [GitBranch(name: "branch-b", hash: "head-b", upstream: "origin/b-only",
                                           isRemote: false, isCurrent: true)]
        fixture.state.selectWorkspaceContext()
        fixture.state.selectChangesRepositoryScope(fixture.a.id)
        fixture.state.updateChangesCommitMessage("Workspace A commit")
        try require(fixture.state.selectedRepositoryID == fixture.b.id,
                    "Workspace Commit fixture did not retain B as the last selected repository.")
        await fixture.state.commitChanges(andPush: true)
        guard case .succeeded(let result) = fixture.state.commitExecutionState else {
            throw IsolationVerificationError(message: "Workspace scope A Commit and Push did not succeed.")
        }
        try require(result.context.repositoryID == fixture.a.id && result.context.branch == "branch-a",
                    "Workspace Commit metadata belongs to the last selected repository B.")
        try require(result.context.pushTarget != "origin/b-only",
                    "Workspace A Commit displayed B's upstream as its Push target.")
        try require(await fixture.operatorState.count(fixture.key("commit", repository: fixture.a)) == 1,
                    "Workspace Commit did not execute against A.")
        try require(await fixture.operatorState.count(fixture.key("push", repository: fixture.a)) == 1,
                    "Workspace Commit's Push did not execute against A.")
        let bCommits = await fixture.operatorState.count(fixture.key("commit", repository: fixture.b))
        let bPushes = await fixture.operatorState.count(fixture.key("push", repository: fixture.b))
        try require(bCommits == 0 && bPushes == 0,
                    "Workspace Commit or Push executed against B.")
    }

    private static func verifyBranchFileRefresh() async throws {
        let branch = GitBranch(name: "feature", hash: "feature-hash", upstream: nil, isRemote: false, isCurrent: false)
        do {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let directory = fixture.root.appendingPathComponent("a", isDirectory: true).standardizedFileURL
            let file = directory.appendingPathComponent("Branch.txt")
            try Data("before".utf8).write(to: file)
            await fixture.operatorState.enableCheckoutFileChanges()
            await fixture.state.loadDirectory(directory)
            fixture.state.selectFile(file)
            try require(await waitUntil { !fixture.state.isLoadingDocument && fixture.state.documentText == "before" },
                        "Foreground checkout fixture did not load the original editor document.")
            try require(fixture.state.fileChildren[directory]?.contains(where: { $0.name == "Branch.txt" }) == true,
                        "Foreground checkout fixture did not cache the original directory.")
            try require(await fixture.state.switchBranch(branch), "Foreground checkout failed unexpectedly.")
            try require(fixture.state.fileChildren[directory]?.contains(where: { $0.name == "After.txt" }) == true,
                        "Checkout did not refresh A's cached directory to include After.txt.")
            try require(await waitUntil { fixture.state.documentText == "after" && !fixture.state.isLoadingDocument },
                        "Checkout did not reload A's open document from before to after.")
        }
        do {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            let aDirectory = fixture.root.appendingPathComponent("a", isDirectory: true).standardizedFileURL
            let bFile = fixture.root.appendingPathComponent("b/Branch.txt").standardizedFileURL
            try Data("before".utf8).write(to: aDirectory.appendingPathComponent("Branch.txt"))
            try Data("B unchanged".utf8).write(to: bFile)
            await fixture.operatorState.enableCheckoutFileChanges()
            await fixture.state.loadDirectory(aDirectory)
            let key = fixture.key("switch", repository: fixture.a)
            await fixture.operatorState.hold(key)
            let task = Task { await fixture.state.switchBranch(branch) }
            await fixture.operatorState.waitForStart(key)
            fixture.state.selectRepositoryContext(fixture.b.id)
            fixture.state.selectFile(bFile)
            try require(await waitUntil { !fixture.state.isLoadingDocument && fixture.state.documentText == "B unchanged" },
                        "Background checkout fixture did not load B's document.")
            await fixture.operatorState.finish(key)
            try require(await task.value, "Background checkout failed unexpectedly.")
            try require(fixture.state.selectedFileURL == bFile && fixture.state.documentText == "B unchanged",
                        "A's background checkout replaced B's selected file or editor text.")
            try require(fixture.state.fileChildren[aDirectory]?.contains(where: { $0.name == "After.txt" }) == true,
                        "A's background checkout did not refresh its own cached directory.")
        }
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private static func verifyMergeSessionWorkspaceOwnership(fails: Bool) async throws {
        let fixture = try Fixture(supportsMergeSessions: true)
        defer { fixture.cleanup() }
        let key = fixture.key("merge-session", repository: fixture.a)
        let conflict = GitConflictFile(path: "Old-Workspace-Conflict.swift", ours: "old", theirs: "incoming",
                                       result: "old conflict", isResolved: false)
        await fixture.operatorState.setMergeSession(GitMergeSessionSnapshot(identity: "old-workspace", files: [conflict]))
        await fixture.operatorState.hold(key)
        if fails { await fixture.operatorState.failNext(key) }
        let task = Task { await fixture.state.reloadMergeSession() }
        await fixture.operatorState.waitForStart(key)
        try require(!fixture.state.hasActiveGitOperations, "Read-only merge session loading unexpectedly blocked workspace switching.")

        let replacementRoot = fixture.root.appendingPathComponent("replacement-workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementRoot.appendingPathComponent("a", isDirectory: true),
                                                withIntermediateDirectories: true)
        fixture.state.openWorkspace(at: replacementRoot)
        let replacement = RegisteredRepository(displayName: "Replacement A", relativePath: "a", isPinned: false)
        fixture.state.repositories = [replacement]
        fixture.state.selectRepositoryContext(replacement.id)
        try require(replacement.id == fixture.a.id, "Workspace replacement fixture did not reuse the same relative repository ID.")
        try require(fixture.state.workspace?.path == replacementRoot.path,
                    "Read-only merge session loading prevented switching to the replacement workspace.")
        await fixture.operatorState.finish(key)
        await task.value
        try require(fixture.state.conflictFiles.isEmpty && fixture.state.resolvedConflictFiles.isEmpty
                        && fixture.state.mergeSourceBranch == nil,
                    "Old workspace merge-session result polluted the replacement repository with the same ID.")
        try require(fixture.state.branchOperationErrorMessage == nil,
                    "Old workspace merge-session error polluted the replacement repository with the same ID.")
        try require(!fixture.state.isGitWriteOperationRunning,
                    "Old workspace merge-session result blocked Git operations in the replacement repository.")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw IsolationVerificationError(message: message) }
    }
}

@MainActor
private final class Fixture {
    let root: URL
    let a = RegisteredRepository(displayName: "A", relativePath: "a", isPinned: false)
    let b = RegisteredRepository(displayName: "B", relativePath: "b", isPinned: false)
    let operatorState: IsolationOperator
    let reads = IsolationReadTracker()
    let state: AppState

    init(supportsMergeSessions: Bool = false) throws {
        operatorState = IsolationOperator(supportsMergeSessions: supportsMergeSessions)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("repodesk-git-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        state = AppState(workspace: WorkspaceSummary(url: root), repositories: [a, b], selectedRepositoryID: a.id,
                         gitRepositoryReader: IsolationReader(tracker: reads), gitRepositoryOperator: operatorState,
                         restoresWorkspaceOnLaunch: false)
        state.repositorySnapshots[a.id] = IsolationReader.snapshot(name: "a")
        state.repositorySnapshots[b.id] = IsolationReader.snapshot(name: "b")
        state.selectRepositoryContext(a.id)
    }

    func key(_ operation: String, repository: RegisteredRepository) -> String { operation + ":" + repository.relativePath }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

private actor IsolationOperator: GitRepositoryOperating {
    nonisolated let supportsMergeSessions: Bool
    private var held: Set<String> = []
    private var failures: Set<String> = []
    private var counts: [String: Int] = [:]
    private var starts: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var completions: [String: CheckedContinuation<Void, Never>] = [:]
    private var conflictRepository: String?
    private var changesCheckoutFiles = false
    private var sessionToReturn: GitMergeSessionSnapshot?

    init(supportsMergeSessions: Bool = false) { self.supportsMergeSessions = supportsMergeSessions }

    func hold(_ key: String) { held.insert(key) }
    func failNext(_ key: String) { failures.insert(key) }
    func setConflictRepository(_ repository: String) { conflictRepository = repository }
    func enableCheckoutFileChanges() { changesCheckoutFiles = true }
    func setMergeSession(_ session: GitMergeSessionSnapshot?) { sessionToReturn = session }
    func count(_ key: String) -> Int { counts[key, default: 0] }
    func waitForStart(_ key: String) async {
        guard counts[key, default: 0] == 0 else { return }
        await withCheckedContinuation { starts[key, default: []].append($0) }
    }
    func finish(_ key: String) {
        held.remove(key)
        completions.removeValue(forKey: key)?.resume()
    }
    private func perform(_ operation: String, repositoryURL: URL) async throws {
        let key = operation + ":" + repositoryURL.lastPathComponent
        counts[key, default: 0] += 1
        starts.removeValue(forKey: key)?.forEach { $0.resume() }
        if held.contains(key) { await withCheckedContinuation { completions[key] = $0 } }
        if failures.remove(key) != nil { throw IsolationVerificationError(message: "Controlled failure: \(key)") }
    }
    func createCommit(repositoryURL: URL, message: String) async throws -> GitCreatedCommit {
        try await perform("commit", repositoryURL: repositoryURL)
        return GitCreatedCommit(hash: "commit-" + repositoryURL.lastPathComponent)
    }
    func fetch(repositoryURL: URL) async throws { try await perform("fetch", repositoryURL: repositoryURL) }
    func pullCurrentBranch(repositoryURL: URL) async throws { try await perform("pull", repositoryURL: repositoryURL) }
    func pushCurrentBranch(repositoryURL: URL) async throws { try await perform("push", repositoryURL: repositoryURL) }
    func switchBranch(repositoryURL: URL, branch: GitBranch) async throws {
        try await perform("switch", repositoryURL: repositoryURL)
        if changesCheckoutFiles {
            try Data("after".utf8).write(to: repositoryURL.appendingPathComponent("Branch.txt"))
            try Data("new after checkout".utf8).write(to: repositoryURL.appendingPathComponent("After.txt"))
        }
    }
    func renameBranch(repositoryURL: URL, branch: GitBranch, to newName: String) async throws { try await perform("rename", repositoryURL: repositoryURL) }
    func mergeBranch(repositoryURL: URL, branch: GitBranch) async throws -> GitMergeOutcome {
        try await perform("merge", repositoryURL: repositoryURL)
        return .merged
    }
    func stashChanges(repositoryURL: URL, message: String?) async throws { try await perform("stash", repositoryURL: repositoryURL) }
    func unstashChanges(repositoryURL: URL, stash: GitStash) async throws { try await perform("unstash", repositoryURL: repositoryURL) }
    func dropStash(repositoryURL: URL, stash: GitStash) async throws { try await perform("drop-stash", repositoryURL: repositoryURL) }
    func listStashes(repositoryURL: URL) async throws -> [GitStash] {
        [GitStash(reference: "stash@{0}", message: repositoryURL.lastPathComponent, hash: "stash-" + repositoryURL.lastPathComponent)]
    }
    func rollbackChanges(repositoryURL: URL, changes: [GitChangeSelection]) async throws { try await perform("rollback", repositoryURL: repositoryURL) }
    func abortMerge(repositoryURL: URL) async throws { try await perform("abort", repositoryURL: repositoryURL) }
    func continueMerge(repositoryURL: URL) async throws { try await perform("continue", repositoryURL: repositoryURL) }
    func mergeSession(repositoryURL: URL) async throws -> GitMergeSessionSnapshot? {
        try await perform("merge-session", repositoryURL: repositoryURL)
        return sessionToReturn
    }
    func conflictFiles(repositoryURL: URL) async throws -> [GitConflictFile] {
        guard repositoryURL.lastPathComponent == conflictRepository else { return [] }
        return [GitConflictFile(path: "Conflict.swift", ours: "ours", theirs: "theirs", result: "conflict", isResolved: false)]
    }
}

private struct IsolationReader: GitRepositoryReading {
    let tracker: IsolationReadTracker
    static func snapshot(name: String) -> GitRepositorySnapshot {
        GitRepositorySnapshot(branch: "branch-" + name, isDetachedHEAD: false, aheadCount: 1, behindCount: 0,
                              changes: [GitFileChange(path: "Changed.swift", originalPath: nil, indexStatus: .modified,
                                                      workTreeStatus: .modified, isUntracked: false, isConflicted: false)], lastCommit: nil)
    }
    func snapshot(repositoryURL: URL) async throws -> GitRepositorySnapshot {
        await tracker.record(repository: repositoryURL.lastPathComponent)
        return Self.snapshot(name: repositoryURL.lastPathComponent)
    }
    func fileDiff(repositoryURL: URL, target: GitDiffTarget, ignoringWhitespace: Bool) async throws -> GitFileDiff {
        GitFileDiff(path: "", originalPath: nil, oldLabel: "", newLabel: "", oldLines: [], newLines: [], hunks: [], isBinary: false)
    }
    func history(repositoryURL: URL, limit: Int, skip: Int, revision: String?, author: String?) async throws -> [GitCommitSummary] { [] }
    func branches(repositoryURL: URL) async throws -> [GitBranch] {
        [GitBranch(name: "branch-" + repositoryURL.lastPathComponent, hash: "head", upstream: "origin/main", isRemote: false, isCurrent: true)]
    }
    func authors(repositoryURL: URL) async throws -> [String] { [] }
    func commit(repositoryURL: URL, hash: String) async throws -> GitCommitDetail {
        GitCommitDetail(summary: GitCommitSummary(hash: hash, subject: "", author: "", authoredAt: nil), files: [])
    }
}

private actor IsolationReadTracker {
    private var reads: [String: Int] = [:]
    func record(repository: String) { reads[repository, default: 0] += 1 }
    func count(repository: String) -> Int { reads[repository, default: 0] }
}
