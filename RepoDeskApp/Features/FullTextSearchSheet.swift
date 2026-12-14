import SwiftUI

@MainActor
struct FullTextSearchSheet: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Bindable private var session: WorkspaceTextSearchSession
    @State private var showsTypeFilter = false
    @FocusState private var isQueryFocused: Bool

    init(appState: AppState) {
        self.appState = appState
        self.session = appState.textSearchSession
    }

    private var presentation: WorkspaceTextSearchPresentation {
        WorkspaceTextSearchPresentation(results: appState.textSearchResults, expansion: session.expansion)
    }

    var body: some View {
        let presentation = self.presentation
        VStack(spacing: 12) {
            HStack {
                Text("全文检索").fontWeight(.semibold)
                Spacer()
                Text(searchScopeLabel).font(.caption).foregroundStyle(.secondary)
            }
            TextField("搜索文件内容", text: $session.query)
                .textFieldStyle(.roundedBorder)
                .focused($isQueryFocused)
                .onChange(of: session.query) { restartSearch() }
                .onSubmit { openSelectedResult() }
                .accessibilityIdentifier("RepoDesk.FullTextSearch.Query")

            HStack(spacing: 8) {
                Button {
                    showsTypeFilter.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                        Text(session.fileFilter.extensions.isEmpty ? "文件类型：全部" : "文件类型：" + session.fileFilter.extensions.sorted().map { "." + $0 }.joined(separator: ", "))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
                .accessibilityIdentifier("RepoDesk.FullTextSearch.FileTypes")
                .popover(isPresented: $showsTypeFilter) {
                    FullTextSearchFileTypeFilter(filter: $session.fileFilter)
                }
                if !session.fileFilter.extensions.isEmpty {
                    Button("清除") { session.fileFilter = WorkspaceTextSearchFileFilter() }
                }
                Button("全部展开") { setAllExpanded(true) }
                    .disabled(presentation.groups.isEmpty || presentation.groups.allSatisfy { session.expansion.isExpanded($0.id) } || appState.textSearchResultsAreStale)
                    .accessibilityIdentifier("RepoDesk.FullTextSearch.ExpandAll")
                Button("全部折叠") { setAllExpanded(false) }
                    .disabled(presentation.groups.isEmpty || presentation.groups.allSatisfy { !session.expansion.isExpanded($0.id) } || appState.textSearchResultsAreStale)
                    .accessibilityIdentifier("RepoDesk.FullTextSearch.CollapseAll")
                Spacer(minLength: 0)
                if appState.isSearchingText {
                    ProgressView().controlSize(.small)
                    Text(appState.textSearchResultsAreStale ? "正在更新，暂保留上次结果…" : "正在搜索…")
                } else if !session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("\(appState.textSearchResults.count) 个匹配行 / \(presentation.groups.count) 个文件")
                    if appState.textSearchResults.count >= AppState.textSearchResultLimit {
                        Text("（达到上限）").help("最多显示 \(AppState.textSearchResultLimit) 个匹配行，可缩小关键词或文件类型范围。")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(height: 24)

            resultsView(presentation)
        }
        .padding(16)
        .frame(width: 760, height: 560)
        .onAppear {
            appState.prepareWorkspaceTextSearch()
            isQueryFocused = true
        }
        .onChange(of: session.fileFilter) { restartSearch() }
        .onChange(of: showsTypeFilter) { _, isPresented in
            if !isPresented { isQueryFocused = true }
        }
        .onChange(of: appState.textSearchResults) {
            session.selection.reconcile(visibleResults: self.presentation.visibleResults)
        }
        .searchResultArrowKeys(
            isEnabled: isQueryFocused && !showsTypeFilter && !appState.textSearchResultsAreStale,
            count: presentation.visibleResults.count,
            selection: Binding(
                get: { SearchResultSelection(index: session.selection.index) },
                set: { session.selection.navigateFromKeyboard(to: $0.index, visibleResults: self.presentation.visibleResults) }
            )
        )
    }

    private func resultsView(_ presentation: WorkspaceTextSearchPresentation) -> some View {
        let selectedID = presentation.visibleResults.indices.contains(session.selection.index)
            ? presentation.visibleResults[session.selection.index].id : nil
        let indices = Dictionary(uniqueKeysWithValues: presentation.visibleResults.enumerated().map { ($0.element.id, $0.offset) })
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(presentation.groups) { group in
                        fileHeader(group)
                        if session.expansion.isExpanded(group.id) {
                            ForEach(group.matches) { result in
                                matchRow(result, index: indices[result.id] ?? 0, isSelected: result.id == selectedID)
                            }
                        }
                    }
                }
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(WorkspaceTextSearchScrollPosition(viewport: session.viewport))
            }
            .onChange(of: session.selection.scrollRequest) {
                guard !appState.textSearchResultsAreStale, let request = session.selection.scrollRequest else { return }
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo(request.resultID, anchor: .center)
                }
            }
        }
        .disabled(appState.textSearchResultsAreStale)
        .overlay {
            if !appState.isSearchingText, !session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               appState.textSearchResults.isEmpty {
                ContentUnavailableView("没有匹配的内容", systemImage: "text.magnifyingglass")
            }
        }
    }

    private func fileHeader(_ group: WorkspaceTextSearchFileGroup) -> some View {
        let isCollapsed = !session.expansion.isExpanded(group.id)
        return Button {
            let selectedID = selectedResult?.id
            session.expansion.toggle(group.id)
            session.selection.reconcile(visibleResults: presentation.visibleResults, preservingID: selectedID)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2).frame(width: 12)
                FileTypeIcon(path: group.fileURL.path)
                Text(group.fileURL.lastPathComponent).fontWeight(.semibold).lineLimit(1)
                Text(relativePath(for: group.fileURL))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("\(group.matches.count) 行").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: .rect(cornerRadius: 5))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(relativePath(for: group.fileURL))
        .accessibilityLabel("\(relativePath(for: group.fileURL))，\(group.matches.count) 个匹配行，\(isCollapsed ? "已折叠" : "已展开")")
        .accessibilityIdentifier("RepoDesk.FullTextSearch.Group.\(group.id)")
    }

    private func matchRow(_ result: WorkspaceTextSearchResult, index: Int, isSelected: Bool) -> some View {
        Button {
            session.selection.index = index
            openSelectedResult()
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text("\(result.line)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(minWidth: 38, alignment: .trailing)
                Text(result.lineText.isEmpty ? " " : result.lineText)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: .rect(cornerRadius: 5))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("第 \(result.line) 行，\(result.lineText)")
        .id(result.id)
    }

    private var selectedResult: WorkspaceTextSearchResult? {
        let visible = presentation.visibleResults
        return visible.indices.contains(session.selection.index) ? visible[session.selection.index] : nil
    }

    private func restartSearch() {
        appState.searchWorkspaceText(query: session.query, fileFilter: session.fileFilter)
    }

    private func setAllExpanded(_ expanded: Bool) {
        let selectedID = selectedResult?.id
        session.expansion.setAllExpanded(expanded)
        session.selection.reconcile(visibleResults: presentation.visibleResults, preservingID: selectedID)
    }

    private func openSelectedResult() {
        guard !appState.textSearchResultsAreStale, let result = selectedResult else { return }
        appState.openWorkspaceTextSearchResult(result)
        dismiss()
    }

    private func relativePath(for url: URL) -> String {
        guard let rootPath = (session.scope?.rootURL ?? appState.visibleWorkspaceRootURL)?.standardizedFileURL.path else { return url.path }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.path
    }

    private var searchScopeLabel: String {
        guard let scope = session.scope, scope.excludesNestedRepositories else { return "工作区" }
        return appState.repositories.first(where: {
            appState.repositoryURL(for: $0)?.standardizedFileURL == scope.rootURL
        })?.name ?? scope.rootURL.lastPathComponent
    }
}

private struct FullTextSearchFileTypeFilter: View {
    @Binding var filter: WorkspaceTextSearchFileFilter
    @State private var customInput = ""
    private let commonTypes = ["java", "xml", "properties", "yml", "yaml", "json", "sql", "swift", "js", "ts", "tsx", "jsx", "vue", "html", "css", "scss", "md", "txt", "sh", "kt", "py", "go", "rs", "toml"]

    private var availableTypes: [String] { Set(commonTypes).union(filter.extensions).sorted() }
    private var parsedInput: Set<String>? { WorkspaceTextSearchFileFilter.parseExtensions(customInput) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("文件类型（可多选）").fontWeight(.semibold)
                Spacer()
                Button("全部类型") { filter.extensions = [] }
                    .disabled(filter.extensions.isEmpty)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    ForEach(availableTypes, id: \.self) { fileExtension in
                        Toggle(".\(fileExtension)", isOn: Binding(
                            get: { filter.extensions.contains(fileExtension) },
                            set: { included in
                                if included { filter.extensions.insert(fileExtension) }
                                else { filter.extensions.remove(fileExtension) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                    }
                }
            }
            .frame(height: 240)
            Divider()
            HStack {
                TextField("其他类型，如 .sql, .yaml", text: $customInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addCustomTypes() }
                    .accessibilityIdentifier("RepoDesk.FullTextSearch.CustomTypes")
                Button("添加") { addCustomTypes() }
                    .disabled(parsedInput?.isEmpty != false)
            }
            Text("扩展名忽略大小写；多个类型用逗号或空格分隔。支持 .java、*.xml；不选择时搜索全部类型。")
                .font(.caption).foregroundStyle(.secondary)
            if parsedInput == nil {
                Text("请输入文件扩展名，不支持路径或其他通配符。")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func addCustomTypes() {
        guard let values = parsedInput, !values.isEmpty else { return }
        filter.extensions.formUnion(values)
        customInput = ""
    }
}
