import SwiftUI

@MainActor
struct HistorySelectionDiffView: View {
    @Bindable var appState: AppState
    @State private var selectedEntryID: String?

    var body: some View {
        Group {
            if let file = appState.selectedCommitFile,
               let changes = appState.selectedHistoryChanges {
                if (file.path as NSString).pathExtension.lowercased() == "jar" {
                    jarDiff(file: file, entries: changes.entriesByPath[file.path] ?? [])
                } else if let comparison = appState.selectedHistoryFileDiff {
                    if let combined = comparison.combined {
                        diffView(combined)
                    } else {
                        VStack(spacing: 0) {
                            if let explanation = comparison.explanation {
                                Text(explanation).font(.caption).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                            }
                            entryPicker(comparison.entries.map(\.change))
                            if let entry = comparison.entries.first(where: { $0.id == preferredEntryID }) ?? comparison.entries.first {
                                diffView(entry.diff, entryID: entry.id)
                                    .id(entry.id)
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("选择一个改动文件", systemImage: "doc.text.magnifyingglass")
                }
            } else {
                ContentUnavailableView("选择一个改动文件", systemImage: "doc.text.magnifyingglass")
            }
        }
        .onChange(of: appState.historyDiffSelection) { _, _ in selectedEntryID = nil }
    }

    private func entryPicker(_ entries: [GitHistorySelectedEntry]) -> some View {
        Picker("所选提交的改动", selection: Binding(
            get: { entries.first(where: { $0.id == preferredEntryID })?.id ?? entries.first?.id ?? "" },
            set: { selectedEntryID = $0 }
        )) {
            ForEach(entries) { entry in
                Text("\(entry.id.prefix(8)) · \(entry.detail.summary.subject)").tag(entry.id)
            }
        }.padding(8)
    }

    private var preferredEntryID: String? {
        if let selectedEntryID { return selectedEntryID }
        guard let saved = appState.historyDiffReturnPosition,
              saved.context.selection == appState.historyDiffSelection else { return nil }
        return saved.context.entryID
    }

    private func diffView(_ diff: GitFileDiff, entryID: String? = nil) -> some View {
        let context = appState.historyDiffContext(for: .file(diff), entryID: entryID)
        return GitDiffView(
            diff: diff,
            ignoresWhitespace: appState.ignoresWhitespaceInDiff,
            toggleIgnoreWhitespace: appState.toggleIgnoreWhitespace,
            jumpToSource: { position in
                // Aggregated line numbers belong to a synthetic version, not the worktree.
                appState.jumpFromHistoryDiff(context, to: diff.path, position: position, highlightsLine: false)
            },
            lockedPresentation: .sideBySide,
            fontSize: CGFloat(appState.fileContentFontSize),
            initialReadingPosition: appState.historyDiffReadingPosition(for: context)
        )
        .onAppear {
            if appState.historyDiffReturnPosition != nil {
                selectedEntryID = entryID
                appState.historyDiffReturnPosition = nil
            }
        }
    }

    private func jarDiff(file: GitCommitFile, entries: [GitHistorySelectedEntry]) -> some View {
        VStack(spacing: 0) {
            Text("JAR 文件按所选提交逐次查看。").font(.caption).foregroundStyle(.secondary).padding(8)
            entryPicker(entries)
            if let entry = entries.first(where: { $0.id == selectedEntryID }) ?? entries.first,
               let repository = appState.selectedRepository, let url = appState.repositoryURL(for: repository) {
                HistoryJarDiffView(repositoryURL: url, hash: entry.detail.summary.hash, file: entry.file,
                    parentHashes: entry.detail.parentHashes, ignoresWhitespace: appState.ignoresWhitespaceInDiff,
                    fontSize: CGFloat(appState.fileContentFontSize))
                    .id("\(repository.id):\(entry.id):\(entry.file.path)")
            }
        }
    }
}
