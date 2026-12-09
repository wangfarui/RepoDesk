import AppKit
import SwiftUI

@MainActor @Observable
final class GitMergeEditorState {
    var document: GitThreeWayMergeDocument
    let undoManager = UndoManager()
    @ObservationIgnored var commitPendingText: (() -> Void)?
    init(document: GitThreeWayMergeDocument) { self.document = document }
    func change(_ operation: (inout GitThreeWayMergeDocument) -> Void) {
        let previous = document
        var next = previous
        operation(&next)
        if next.changes == previous.changes,
           next.whitespacePolicy == previous.whitespacePolicy,
           GitMergeResultEdit.sameText(next.result, previous.result),
           GitMergeResultEdit.sameText(next.base, previous.base),
           GitMergeResultEdit.sameText(next.ours, previous.ours),
           GitMergeResultEdit.sameText(next.theirs, previous.theirs) { return }
        replace(next)
    }
    func editResult(_ source: String, using edit: GitMergeResultEdit) {
        var next = document
        next.editResult(source, using: edit)
        replace(next)
    }

    private func replace(_ value: GitThreeWayMergeDocument) {
        let previous = document
        undoManager.registerUndo(withTarget: self) { $0.replace(previous) }
        document = value
    }
}

enum GitMergeHighlight: String, CaseIterable { case words = "Highlight words", characters = "Highlight characters", lines = "Highlight lines", none = "Do not highlight" }
@MainActor @Observable
final class GitMergeViewSettings {
    var highlight = GitMergeHighlight.words
    var showLineNumbers = true
    var showWhitespaces = false
    var showIndentGuides = false
    var softWrap = false
    var syntaxHighlighting = true
    var breadcrumbs = "Don't show"
}

/// The native editor region owns its clipping, gutters and connecting dividers.
/// A gutter action targets its change ID, independently of caret/navigation.
@MainActor
struct GitMergeTextPanes: NSViewRepresentable {
    let state: GitMergeEditorState
    let selectedID: Int?
    let fontSize: CGFloat
    let collapsed: Bool
    let syncScroll: Bool
    let onSelect: (Int) -> Void
    var onExpand: () -> Void = {}
    var settings: GitMergeViewSettings? = nil
    var fileExtension = "txt"
    var onNavigate: (Int) -> Void = { _ in }
    var onCompareClipboard: (String) -> Void = { _ in }
    var showsBlame = false
    var blame: GitMergeConflictBlame?
    var annotatedResult: String?
    var onAnnotate: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> MergeCanvasView { context.coordinator.makeView() }
    func updateNSView(_ nsView: MergeCanvasView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.enabled = context.environment.isEnabled
        context.coordinator.update()
    }
    static func dismantleNSView(_ nsView: MergeCanvasView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GitMergeTextPanes
        var enabled = true
        let fallbackSettings = GitMergeViewSettings()
        var settings: GitMergeViewSettings { parent.settings ?? fallbackSettings }
        var canvas: MergeCanvasView!
        var scrolls: [NSScrollView] = []
        var texts: [MergeCodeTextView] = []
        var gutters: [MergeChangeGutter] = []
        var dividers: [MergeChangeDivider] = []
        var offsets: [[Int]] = []
        var updating = false, scrolling = false
        var lastSelectedID: Int?
        var nativeSelectionID: Int?
        private var lastFontSize: CGFloat?
        private var lastCollapsed = false
        private var lastHighlight: GitMergeHighlight?
        private var syntaxEnabled = false
        private var syntaxTasks: [Task<Void, Never>?] = [nil, nil, nil]
        private var syntaxRevisions = [0, 0, 0]
        private var visibleChanges: [[GitMergeChange]] = [[], [], []]
        private var options: [[Int: [String]]] = [[:], [:], [:]]
        private var resizeAnchors: [Int]?
        private var pendingEdit: (range: NSRange, replacement: String)?
        var lastDocument: GitThreeWayMergeDocument?
        init(_ parent: GitMergeTextPanes) { self.parent = parent }

        func makeView() -> MergeCanvasView {
            canvas = MergeCanvasView()
            canvas.coordinator = self
            canvas.setAccessibilityIdentifier("RepoDesk.MergeConflictEditor.Canvas")
            for pane in 0..<3 {
                let scroll = NSScrollView()
                scroll.borderType = .noBorder
                scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
                scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
                scroll.automaticallyAdjustsContentInsets = false
                scroll.wantsLayer = true; scroll.layer?.masksToBounds = true
                scroll.backgroundColor = .textBackgroundColor
                scroll.identifier = NSUserInterfaceItemIdentifier("RepoDesk.MergeConflictEditor.\(["yours", "result", "theirs"][pane]).Document")
                let text = MergeCodeTextView(frame: .zero)
                text.isRichText = false; text.importsGraphics = false
                text.isEditable = pane == 1; text.isSelectable = true
                text.smartInsertDeleteEnabled = false
                text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
                text.isAutomaticTextReplacementEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
                text.isContinuousSpellCheckingEnabled = false; text.allowsUndo = false
                text.mergeUndoManager = parent.state.undoManager
                text.mergeCoordinator = self
                text.mergePane = pane
                text.isVerticallyResizable = false
                text.isHorizontallyResizable = false
                text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                text.textContainerInset = NSSize(width: 4, height: 6)
                text.textContainer?.widthTracksTextView = false
                text.textContainer?.lineFragmentPadding = 0
                text.layoutManager?.backgroundLayoutEnabled = false
                text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                text.delegate = self
                text.wantsLayer = true; text.layer?.masksToBounds = true
                text.setAccessibilityIdentifier("RepoDesk.MergeConflictEditor.\(["yours", "result", "theirs"][pane]).Text")
                let documentView = MergePaneDocumentView()
                documentView.wantsLayer = true
                documentView.layer?.masksToBounds = true
                documentView.addSubview(text)
                scroll.documentView = documentView
                let gutter = MergeChangeGutter(pane: pane)
                gutter.coordinator = self
                canvas.addSubview(scroll); canvas.addSubview(gutter)
                texts.append(text); scrolls.append(scroll); gutters.append(gutter)
                scroll.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                text.contextMenu = { [weak self] event in self?.menu(for: pane, event: event) }
                text.navigate = parent.onNavigate
            }
            for side in 0..<2 {
                let divider = MergeChangeDivider(side: side)
                divider.coordinator = self; dividers.append(divider); canvas.addSubview(divider)
            }
            canvas.relayout = { [weak self] in self?.layout() }
            parent.state.commitPendingText = { [weak self] in self?.commitText() }
            texts[1].compositionEnded = { [weak self] in self?.commitText() }
            update()
            return canvas
        }
        func stop() {
            NotificationCenter.default.removeObserver(self)
            parent.state.commitPendingText = nil
            for task in syntaxTasks { task?.cancel() }
        }
        func commitText() {
            guard texts.count == 3 else { return }
            if texts[1].hasMarkedText() {
                texts[1].unmarkText()
                guard !texts[1].hasMarkedText() else { return }
            }
            let source = texts[1].string
            if let edit = GitMergeResultEdit(from: parent.state.document.result, to: source) {
                parent.state.editResult(source, using: edit)
            }
        }
        func update(resultEdit: GitMergeResultEdit? = nil) {
            guard texts.count == 3 else { return }
            updating = true
            defer { updating = false }
            if texts[1].isEditable != enabled { texts[1].isEditable = enabled }
            let document = parent.state.document
            let strings = [document.ours, document.result, document.theirs]
            let previousStrings = lastDocument.map { [$0.ours, $0.result, $0.theirs] }
            let fontChanged = lastFontSize != parent.fontSize
            let collapseChanged = lastCollapsed != parent.collapsed
            let changesChanged = lastDocument?.changes != document.changes
            let highlightingChanged = lastHighlight != settings.highlight
            let syntaxChanged = syntaxEnabled != settings.syntaxHighlighting
            let rowHeight = ceil(parent.fontSize * 1.5)
            let attributes = Self.textAttributes(fontSize: parent.fontSize, rowHeight: rowHeight)
            var refreshResultRows = false
            if offsets.isEmpty { offsets = Array(repeating: [0], count: 3) }
            for pane in texts.indices {
                let text = texts[pane]
                let source = strings[pane]
                let sourceChanged = previousStrings.map { !GitMergeResultEdit.sameText($0[pane], source) } ?? true
                text.navigate = parent.onNavigate
                text.expandFold = parent.onExpand
                if text.showIndentGuides != settings.showIndentGuides {
                    text.showIndentGuides = settings.showIndentGuides
                    invalidatePaneDisplay(pane)
                }
                if let layout = text.layoutManager, layout.showsInvisibleCharacters != settings.showWhitespaces {
                    layout.showsInvisibleCharacters = settings.showWhitespaces
                }
                if !text.hasMarkedText() {
                    if sourceChanged {
                        let nativeEdit = pane == 1 ? resultEdit : nil
                        let edit = nativeEdit ?? text.replaceText(with: source, attributes: attributes, isInitial: previousStrings == nil)
                        let previous = previousStrings?[pane]
                        if let previous, let edit,
                           (previous as NSString).rangeOfCharacter(from: .newlines, range: edit.original).location == NSNotFound,
                           (source as NSString).rangeOfCharacter(from: .newlines, range: edit.replacement).location == NSNotFound {
                            offsets[pane] = Self.shiftedOffsets(offsets[pane], edit: edit)
                            if pane == 1 { refreshResultRows = settings.softWrap }
                        } else {
                            offsets[pane] = SourceLineIndex(text: source).lineStartOffsets
                            if pane == 1 { refreshResultRows = previous != nil }
                        }
                        text.updateLineMetrics(offsets[pane], length: (source as NSString).length)
                    }
                    if fontChanged || collapseChanged || (parent.collapsed && (changesChanged || sourceChanged)) {
                        configureGeometry(pane, attributes: attributes)
                    }
                    if sourceChanged || syntaxChanged {
                        scheduleSyntax(for: pane, source: source, enabled: settings.syntaxHighlighting)
                    }
                }
                if sourceChanged || highlightingChanged || changesChanged {
                    let bandColors = Dictionary<Int, NSColor>(uniqueKeysWithValues: document.changes.compactMap { change in
                        guard settings.highlight != .none, pending(change, pane: pane) else { return nil }
                        return (change.id, color(change).withAlphaComponent(0.32))
                    })
                    let previousChanges = lastDocument?.changes
                    let paneChangesChanged = previousChanges?.map { range($0, pane) } != document.changes.map { range($0, pane) }
                        || text.bandColors != bandColors
                    if sourceChanged || highlightingChanged || paneChangesChanged || (pane == 1 && changesChanged) {
                        text.bandColors = bandColors
                        text.differenceHighlight.invalidate()
                        invalidatePaneDisplay(pane)
                    }
                    if sourceChanged || changesChanged { options[pane].removeAll(keepingCapacity: true) }
                }
            }
            lastDocument = document
            lastFontSize = parent.fontSize
            lastCollapsed = parent.collapsed
            lastHighlight = settings.highlight
            syntaxEnabled = settings.syntaxHighlighting
            updateBlame()
            layout(refreshDecorations: false)
            if parent.selectedID != lastSelectedID {
                lastSelectedID = parent.selectedID
                if parent.selectedID == nativeSelectionID { nativeSelectionID = nil }
                else if let change = document.changes.first(where: { $0.id == parent.selectedID }) {
                    for pane in 0..<3 {
                        let r = range(change, pane)
                        let y = documentY(r.start, pane)
                        scrolls[pane].contentView.scroll(to: NSPoint(x: scrolls[pane].contentView.bounds.minX, y: max(0, y - parent.fontSize * 4)))
                        scrolls[pane].reflectScrolledClipView(scrolls[pane].contentView)
                    }
                }
            }
            if refreshResultRows { texts[1].refreshVisibleRows() }
            redrawDecorations()
        }
        func layout(refreshDecorations: Bool = true) {
            guard canvas != nil, scrolls.count == 3 else { return }
            let previous = updating; updating = true
            defer { updating = previous }
            let width = max(0, (canvas.bounds.width - 64) / 3), height = canvas.bounds.height
            for pane in 0..<3 {
                let origin = CGFloat(pane) * (width + 32)
                let blameWidth = parent.showsBlame ? min(GitBlamePalette.annotationWidth, floor(width * 0.40)) : 0
                gutters[pane].blameWidth = blameWidth
                let lineWidth: CGFloat = pane == 1 ? (settings.showLineNumbers ? 42 : 16) : (settings.showLineNumbers ? 72 : 44)
                let gutterWidth = lineWidth + blameWidth
                let gutterX = pane == 0 ? origin + width - gutterWidth : origin
                let codeX = pane == 0 ? origin : origin + gutterWidth
                gutters[pane].frame = NSRect(x: gutterX, y: 0, width: gutterWidth, height: height)
                let frame = NSRect(x: codeX, y: 0, width: max(0, width - gutterWidth), height: height)
                if scrolls[pane].frame != frame {
                    scrolls[pane].frame = frame
                    scrolls[pane].tile()
                }
                texts[pane].fitDocument(wrap: settings.softWrap, deferWrapping: resizeAnchors != nil)
            }
            for side in 0..<2 {
                dividers[side].frame = NSRect(x: CGFloat(side + 1) * width + CGFloat(side) * 32, y: 0, width: 32, height: height)
            }
            if refreshDecorations { redrawDecorations() }
        }
        func beginLiveResize() {
            resizeAnchors = settings.softWrap ? texts.indices.map { viewportLines($0).lowerBound } : nil
        }
        func finishLiveResize() {
            guard let anchors = resizeAnchors else { return }
            resizeAnchors = nil
            let previous = updating
            updating = true
            layout(refreshDecorations: false)
            for pane in texts.indices where settings.softWrap {
                let scroll = scrolls[pane]
                let y = documentY(offsets[pane][min(anchors[pane], offsets[pane].count - 1)], pane)
                texts[pane].fitDocument(wrap: true, deferWrapping: false)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, y - texts[pane].textContainerInset.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            updating = previous
            redrawDecorations()
        }
        private static func shiftedOffsets(_ offsets: [Int], edit: GitMergeResultEdit) -> [Int] {
            let delta = edit.replacement.length - edit.original.length
            guard delta != 0 else { return offsets }
            var updated = offsets
            let nextLine = line(edit.original.location, offsets) + 1
            for index in nextLine..<offsets.count { updated[index] += delta }
            return updated
        }
        private static func textAttributes(fontSize: CGFloat, rowHeight: CGFloat) -> [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = rowHeight
            paragraph.maximumLineHeight = rowHeight
            return [.font: GitMergeAppearance.codeFont(fontSize), .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph]
        }
        private func configureGeometry(_ pane: Int, attributes: [NSAttributedString.Key: Any]) {
            let text = texts[pane]
            guard let storage = text.textStorage else { return }
            storage.beginEditing()
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            text.typingAttributes = attributes
            text.foldMarkers = []
            text.foldedOffsets = []
            let changes = parent.state.document.changes
            if parent.collapsed && !changes.isEmpty {
                var hiddenLines = IndexSet(integersIn: offsets[pane].indices)
                for change in changes {
                    let r = range(change, pane)
                    let start = max(0, Self.line(r.start, offsets[pane]) - 3)
                    let end = min(offsets[pane].count - 1, Self.line(r.end, offsets[pane]) + 3)
                    hiddenLines.remove(integersIn: start..<(end + 1))
                }
                let hidden = NSMutableParagraphStyle()
                hidden.minimumLineHeight = 0.01
                hidden.maximumLineHeight = 0.01
                for lines in hiddenLines.rangeView {
                    let start = offsets[pane][lines.lowerBound]
                    let end = lines.upperBound < offsets[pane].count ? offsets[pane][lines.upperBound] : storage.length
                    let markerEnd = lines.lowerBound + 1 < offsets[pane].count ? offsets[pane][lines.lowerBound + 1] : end
                    text.foldMarkers.append((start, lines.count))
                    text.foldedOffsets.insert(integersIn: start..<(end + (lines.upperBound == offsets[pane].count ? 1 : 0)))
                    storage.addAttribute(.foregroundColor, value: NSColor.clear, range: NSRange(location: start, length: end - start))
                    if markerEnd < end {
                        storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .paragraphStyle: hidden],
                                              range: NSRange(location: markerEnd, length: end - markerEnd))
                    }
                }
            }
            storage.endEditing()
            text.rowHeight = ceil(parent.fontSize * 1.5)
            text.invalidateDocumentSize()
            text.syntaxHighlight.invalidate()
            text.differenceHighlight.invalidate()
        }
        private func pending(_ change: GitMergeChange, pane: Int) -> Bool {
            pane == 1 ? !change.isResolved : (pane == 0 ? change.oursState : change.theirsState) == .pending
        }
        private func scheduleSyntax(for pane: Int, source: String, enabled: Bool) {
            syntaxTasks[pane]?.cancel()
            syntaxTasks[pane] = nil
            syntaxRevisions[pane] += 1
            let revision = syntaxRevisions[pane]
            let text = texts[pane]
            text.syntax = GitMergeSyntax.Plan()
            text.syntaxHighlight.invalidate()
            guard enabled, parent.fileExtension == "java" || parent.fileExtension == "xml" else { return }
            let fileExtension = parent.fileExtension
            let delay: Duration? = pane == 1 && lastDocument != nil ? .milliseconds(180) : nil
            syntaxTasks[pane] = Task { [weak self] in
                let work = Task.detached(priority: .utility) {
                    if let delay {
                        do { try await Task.sleep(for: delay) } catch { return GitMergeSyntax.Plan() }
                    }
                    return GitMergeSyntax.Plan(source, fileExtension: fileExtension)
                }
                let plan = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                guard !Task.isCancelled, let self, syntaxRevisions[pane] == revision,
                      !text.hasMarkedText(), GitMergeResultEdit.sameText(text.string, source) else { return }
                text.syntax = plan
                text.syntaxHighlight.invalidate()
                refreshHighlights(pane)
                invalidatePaneDisplay(pane)
            }
        }
        private func invalidatePaneDisplay(_ pane: Int) {
            let text = texts[pane]
            guard let layout = text.layoutManager, let storage = text.textStorage, storage.length > 0 else { return }
            // TextKit tracks display invalidations without laying out unvisited text.
            let lines = viewportLines(pane, padding: 2)
            let start = min(storage.length, offsets[pane][lines.lowerBound])
            let end = lines.upperBound + 1 < offsets[pane].count ? offsets[pane][lines.upperBound + 1] : storage.length
            if end > start {
                layout.invalidateDisplay(forCharacterRange: NSRange(location: start, length: min(storage.length, end) - start))
            }
        }
        func changesInViewport(_ pane: Int) -> [GitMergeChange] { visibleChanges[pane] }
        func operations(_ change: GitMergeChange, pane: Int) -> [String] {
            if let cached = options[pane][change.id] { return cached }
            let document = parent.state.document
            var result: [String] = []
            if pane == 1 {
                if document.simpleResolution(for: change) != nil { result = ["Resolve"] }
            } else if pending(change, pane: pane), document.isChange(change, side: pane == 0 ? .ours : .theirs) {
                result = ["Ignore", "Accept"]
            }
            options[pane][change.id] = result
            return result
        }
        private func refreshHighlights(_ pane: Int) {
            let previous = updating
            updating = true
            defer { updating = previous }
            let text = texts[pane]
            guard !text.hasMarkedText(), let layout = text.layoutManager else { return }
            let lines = viewportLines(pane, padding: 3)
            let full = text.textStorage?.length ?? 0
            let start = offsets[pane][lines.lowerBound]
            let end = lines.upperBound + 1 < offsets[pane].count ? offsets[pane][lines.upperBound + 1] : full
            guard start <= end, end <= full else { return }
            let visible = NSRange(location: start, length: end - start)
            text.syntaxHighlight.update(covering: visible, length: full, layout: layout) {
                var displayed = IndexSet(integersIn: start..<end)
                displayed.subtract(text.foldedOffsets)
                for range in displayed.rangeView {
                    let content = NSRange(location: range.lowerBound, length: range.count)
                    for span in text.syntax.inRange(content) {
                        let r = NSIntersectionRange(span.range, content)
                        if r.length > 0 { layout.addTemporaryAttribute(.foregroundColor, value: span.color.appKitColor, forCharacterRange: r) }
                    }
                }
            }
            text.differenceHighlight.update(covering: visible, length: full, layout: layout) {
                guard settings.highlight == .words || settings.highlight == .characters else { return }
                let document = parent.state.document
                for change in visibleChanges[pane] where pending(change, pane: pane) {
                    let r = range(change, pane)
                    guard r.length > 0, NSIntersectionRange(r.nsRange, visible).length > 0 else { continue }
                    let current = GitThreeWayMergeDocument.slice(pane == 0 ? document.ours : pane == 1 ? document.result : document.theirs, r)
                    let comparison = pane == 1
                        ? document.content(change.theirsState == .pending ? .theirs : .ours, change: change)
                        : GitThreeWayMergeDocument.slice(document.base, change.baseRange)
                    let color = color(change).withAlphaComponent(0.8)
                    for inner in GitMergeSyntax.changedRanges(current, comparedTo: comparison, words: settings.highlight == .words) {
                        let highlighted = NSIntersectionRange(visible, NSRange(location: r.start + inner.location, length: inner.length))
                        if highlighted.length > 0 { layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: highlighted) }
                    }
                }
            }
        }
        func range(_ change: GitMergeChange, _ pane: Int) -> GitMergeTextRange {
            pane == 0 ? change.oursRange : pane == 1 ? change.resultRange : change.theirsRange
        }
        func color(_ change: GitMergeChange) -> NSColor {
            if change.isConflict { return GitMergeAppearance.conflict }
            if change.baseRange.length == 0 { return GitMergeAppearance.added }
            if change.oursRange.length == 0 || change.theirsRange.length == 0 { return GitMergeAppearance.deleted }
            return GitMergeAppearance.modified
        }
        func documentY(_ offset: Int, _ pane: Int) -> CGFloat {
            let text = texts[pane]
            // Unvisited lines have an estimate. Visible decorations use TextKit's actual positions.
            if text.usesFixedRows, !text.hasLaidOut(offset) {
                return CGFloat(Self.line(offset, offsets[pane])) * text.rowHeight + text.textContainerInset.height
            }
            return text.laidOutY(offset)
        }
        func viewportLines(_ pane: Int, padding: Int = 0) -> ClosedRange<Int> {
            let text = texts[pane]
            let bounds = scrolls[pane].contentView.bounds
            guard let layout = text.layoutManager, let container = text.textContainer else { return 0...0 }
            let contentRect = NSRect(x: 0, y: max(0, bounds.minY - text.textContainerInset.height),
                                     width: text.bounds.width, height: bounds.height)
            let final = offsets[pane].count - 1
            let first: Int
            let last: Int
            if text.usesFixedRows {
                // Drawing can ask TextKit for exact geometry after it lays out the viewport.
                let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: contentRect, in: container)
                if glyphs.length > 0 {
                    let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                    first = Self.line(chars.location, offsets[pane])
                    last = Self.line(NSMaxRange(chars), offsets[pane])
                } else {
                    first = max(0, Int(contentRect.minY / text.rowHeight))
                    last = max(first, Int(contentRect.maxY / text.rowHeight))
                }
            } else {
                let glyphs = layout.glyphRange(forBoundingRect: contentRect, in: container)
                let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                first = Self.line(chars.location, offsets[pane])
                last = Self.line(NSMaxRange(chars), offsets[pane])
            }
            return min(final, max(0, first - padding))...min(final, last + padding)
        }
        func rect(_ change: GitMergeChange, _ pane: Int) -> NSRect {
            let r = range(change, pane), scroll = scrolls[pane]
            let top = documentY(r.start, pane) - scroll.contentView.bounds.minY
            let bottom = documentY(r.end, pane) - scroll.contentView.bounds.minY
            return NSRect(x: 0, y: top, width: gutters[pane].bounds.width, height: max(1, bottom - top))
        }
        private func updateBlame() {
            let blame = parent.showsBlame ? parent.blame : nil
            gutters[0].configureBlame(blame?.yours ?? [:])
            let resultMatches = parent.annotatedResult == parent.state.document.result && !texts[1].hasMarkedText()
            gutters[1].configureBlame(resultMatches ? blame?.result ?? [:] : [:])
            gutters[2].configureBlame(blame?.theirs ?? [:])
        }

        func blameMenuItem() -> NSMenuItem {
            let item = MergeMenuItem(title: "Annotate with Git Blame", enabled: enabled) { [weak self] in
                self?.parent.onAnnotate()
            }
            item.state = parent.showsBlame ? .on : .off
            return item
        }

        func redrawDecorations() {
            let previous = updating
            updating = true
            defer { updating = previous }
            guard offsets.count == texts.count else { return }
            for pane in texts.indices {
                let lines = viewportLines(pane, padding: 4)
                visibleChanges[pane] = parent.state.document.changes.filter {
                    let r = range($0, pane)
                    return Self.line(r.start, offsets[pane]) <= lines.upperBound && Self.line(r.end, offsets[pane]) >= lines.lowerBound
                }
                refreshHighlights(pane)
                gutters[pane].updateActions()
                gutters[pane].needsDisplay = true
                if settings.softWrap || texts[pane].usesFixedRows {
                    texts[pane].fitDocument(wrap: settings.softWrap, deferWrapping: resizeAnchors != nil)
                }
            }
            for divider in dividers { divider.needsDisplay = true }
        }
        func perform(_ changeID: Int, pane: Int, action: String, flags: NSEvent.ModifierFlags = []) {
            guard enabled else { return }
            nativeSelectionID = changeID == parent.selectedID ? nil : changeID; parent.onSelect(changeID)
            parent.state.commitPendingText?()
            parent.state.change { document in
                let side: GitConflictSide = pane == 0 ? .ours : .theirs
                switch action {
                case "Accept": document.accept(changeID, side: side, resolveBoth: flags.contains(.control))
                case "Ignore": document.ignore(changeID, side: side, resolveBoth: flags.contains(.control))
                case "ResolveLeft": document.accept(changeID, side: .ours, resolveBoth: true)
                case "ResolveRight": document.accept(changeID, side: .theirs, resolveBoth: true)
                case "Resolve": document.resolveSimpleConflict(changeID)
                case "Reset": document.reset(changeID)
                default: document.markResolved(changeID)
                }
            }
            update()
        }
        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            guard enabled, textView === texts[1] else { return false }
            if parent.collapsed { parent.onExpand() }
            pendingEdit = replacementString.map { (affectedCharRange, $0) }
            return true
        }
        func textDidChange(_ notification: Notification) {
            guard !updating, notification.object as? NSTextView === texts[1] else { return }
            let proposal = pendingEdit
            pendingEdit = nil
            if texts[1].hasMarkedText() {
                gutters[1].configureBlame([:])
                return
            }
            let source = texts[1].string
            let previous = parent.state.document.result
            let edit = proposal.flatMap { GitMergeResultEdit(from: previous, to: source, range: $0.range, replacement: $0.replacement) }
                ?? GitMergeResultEdit(from: previous, to: source)
            guard let edit else { return }
            parent.state.editResult(source, using: edit)
            update(resultEdit: edit)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, let text = notification.object as? NSTextView, let pane = texts.firstIndex(where: { $0 === text }) else { return }
            if let change = change(at: text.selectedRange().location, pane: pane) {
                nativeSelectionID = change.id == parent.selectedID ? nil : change.id; parent.onSelect(change.id)
            }
        }
        func change(at offset: Int, pane: Int) -> GitMergeChange? {
            parent.state.document.changes.first { let r = range($0, pane); return offset >= r.start && offset <= r.end }
        }
        @objc private func scrolled(_ notification: Notification) {
            guard !updating, !scrolling, let clip = notification.object as? NSClipView,
                  let source = scrolls.firstIndex(where: { $0.contentView === clip }) else { return }
            scrolling = true
            defer { scrolling = false; redrawDecorations() }
            guard parent.syncScroll else { return }
            let line = viewportLines(source).lowerBound
            let residual = clip.bounds.minY - documentY(offsets[source][line], source)
            for target in 0..<3 where target != source {
                let targetLine = mappedLine(line, from: source, to: target)
                let y = documentY(offsets[target][targetLine], target) + residual
                let scroll = scrolls[target]
                let size = scroll.documentView?.bounds.size ?? .zero
                scroll.contentView.scroll(to: NSPoint(x: min(max(0, clip.bounds.minX), max(0, size.width - scroll.contentView.bounds.width)),
                                                      y: min(max(0, y), max(0, size.height - scroll.contentView.bounds.height))))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        private func mappedLine(_ line: Int, from: Int, to: Int) -> Int {
            var anchors = [(0, 0)]
            for change in parent.state.document.changes {
                let a = range(change, from), b = range(change, to)
                anchors.append((Self.line(a.start, offsets[from]), Self.line(b.start, offsets[to])))
                anchors.append((Self.line(a.end, offsets[from]), Self.line(b.end, offsets[to])))
            }
            anchors.append((offsets[from].count - 1, offsets[to].count - 1))
            for i in 1..<anchors.count where line <= anchors[i].0 {
                let a = anchors[i - 1], b = anchors[i]
                return min(offsets[to].count - 1, max(0, b.0 == a.0 ? b.1 : a.1 + Int(Double(line - a.0) * Double(b.1 - a.1) / Double(b.0 - a.0))))
            }
            return offsets[to].count - 1
        }
        static func line(_ offset: Int, _ values: [Int]) -> Int {
            var low = 0, high = values.count
            while low < high { let mid = (low + high) / 2; if values[mid] <= offset { low = mid + 1 } else { high = mid } }
            return max(0, low - 1)
        }
        func menu(for pane: Int, event: NSEvent) -> NSMenu {
            let text = texts[pane]
            let point = text.convert(event.locationInWindow, from: nil)
            let character = text.characterIndexForInsertion(at: point)
            let selected = text.selectedRange()
            let changes = parent.state.document.changes.filter {
                let r = range($0, pane)
                return selected.length > 0 ? NSIntersectionRange(r.nsRange, selected).length > 0 : (character >= r.start && character <= r.end)
            }
            let menu = NSMenu(); menu.autoenablesItems = false
            func add(_ title: String, enabled: Bool = true, _ action: @escaping @MainActor () -> Void) {
                let item = MergeMenuItem(title: title, enabled: enabled && self.enabled, action: action)
                menu.addItem(item)
            }
            let leftPending = changes.contains { !$0.isResolved && $0.oursState == .pending && parent.state.document.isChange($0, side: .ours) }
            let rightPending = changes.contains { !$0.isResolved && $0.theirsState == .pending && parent.state.document.isChange($0, side: .theirs) }
            add("Accept Left Side", enabled: leftPending) { for c in changes { self.perform(c.id, pane: 0, action: "Accept") } }
            add("Accept Right Side", enabled: rightPending) { for c in changes { self.perform(c.id, pane: 2, action: "Accept") } }
            add("Resolve using Left", enabled: leftPending) { for c in changes { self.perform(c.id, pane: pane, action: "ResolveLeft") } }
            add("Resolve using Right", enabled: rightPending) { for c in changes { self.perform(c.id, pane: pane, action: "ResolveRight") } }
            add("Ignore Left Side", enabled: leftPending) { for c in changes { self.perform(c.id, pane: 0, action: "Ignore") } }
            add("Ignore Right Side", enabled: rightPending) { for c in changes { self.perform(c.id, pane: 2, action: "Ignore") } }
            add("Resolve Simple Conflicts", enabled: changes.contains { parent.state.document.simpleResolution(for: $0) != nil }) { for c in changes { self.perform(c.id, pane: pane, action: "Resolve") } }
            add("Ignore", enabled: changes.contains { !$0.isResolved }) { for c in changes { self.perform(c.id, pane: pane, action: "Mark") } }
            add("Reset Change", enabled: changes.contains(where: \.isResolved)) { for c in changes where c.isResolved { self.perform(c.id, pane: pane, action: "Reset") } }
            menu.addItem(.separator())
            add("Undo", enabled: parent.state.undoManager.canUndo) { self.parent.state.undoManager.undo() }
            add("Redo", enabled: parent.state.undoManager.canRedo) { self.parent.state.undoManager.redo() }
            add("Cut", enabled: pane == 1 && selected.length > 0) { text.cut(nil) }
            add("Copy", enabled: selected.length > 0) { text.copy(nil) }
            add("Paste", enabled: pane == 1) { text.paste(nil) }
            add("Select All") { text.selectAll(nil) }
            menu.addItem(.separator())
            add("Compare with Clipboard") { self.parent.onCompareClipboard(text.string) }
            menu.addItem(blameMenuItem())
            return menu
        }
    }
}

@MainActor final class MergeCanvasView: NSView {
    weak var coordinator: GitMergeTextPanes.Coordinator?
    var relayout: (() -> Void)?
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.masksToBounds = true }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    override func layout() { super.layout(); relayout?() }
    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        coordinator?.beginLiveResize()
    }
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        coordinator?.finishLiveResize()
    }
}

@MainActor final class MergeChangeGutter: NSView {
    let pane: Int
    weak var coordinator: GitMergeTextPanes.Coordinator?
    private var buttons: [String: MergeGutterButton] = [:]
    var blameWidth: CGFloat = 0
    private(set) var blameLines: [Int: GitBlameLine] = [:]
    private var blameColorScale = GitBlameColorScale(dates: [Date]())
    private var blameRects: [Int: NSRect] = [:]

    private var lineGutterOrigin: CGFloat { pane == 0 ? 0 : blameWidth }
    private var blameOrigin: CGFloat { pane == 0 ? bounds.width - blameWidth : 0 }

    func configureBlame(_ lines: [Int: GitBlameLine]) {
        guard blameLines != lines else { return }
        blameLines = lines
        blameColorScale = GitBlameColorScale(dates: lines.values.compactMap { $0.isUncommitted ? nil : $0.authoredAt })
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let coordinator else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(coordinator.blameMenuItem())
        return menu
    }

    override var isFlipped: Bool { true }
    init(pane: Int) { self.pane = pane; super.init(frame: .zero); wantsLayer = true; layer?.masksToBounds = true }
    required init?(coder: NSCoder) { nil }
    func updateActions() {
        guard let c = coordinator, c.texts.count == 3 else { return }
        var required = Set<String>()
        for change in c.changesInViewport(pane) {
            let r = c.rect(change, pane)
            guard r.maxY >= 0, r.minY < bounds.height else { continue }
            for operation in c.operations(change, pane: pane) {
                let key = "\(change.id).\(operation)"
                required.insert(key)
                let button = buttons[key] ?? MergeGutterButton()
                if buttons[key] == nil { buttons[key] = button; addSubview(button) }
                let x: CGFloat = pane == 0 ? (operation == "Ignore" ? 8 : 27) : (pane == 1 ? 3 : (operation == "Accept" ? 23 : 43))
                button.frame = NSRect(x: lineGutterOrigin + x, y: max(-16, r.minY - 1), width: 18, height: 18)
                button.image = GitMergeAppearance.actionIcon(operation, pane: pane, append: change.hasAppliedSide)
                button.isEnabled = c.enabled
                button.toolTip = operation + (change.isConflict && operation != "Resolve" ? " (Ctrl+Click to resolve conflict)" : "")
                button.setAccessibilityLabel("\(operation) \(pane == 0 ? "Left" : pane == 2 ? "Right" : "Simple Conflict") — change \(change.id + 1)")
                button.identifier = NSUserInterfaceItemIdentifier("RepoDesk.MergeConflictEditor.Block.\(change.id).\(pane).\(operation)")
                let actionPane = pane
                button.handler = { [weak c] flags in c?.perform(change.id, pane: actionPane, action: operation, flags: flags) }
            }
        }
        for key in Array(buttons.keys) where !required.contains(key) { buttons.removeValue(forKey: key)?.removeFromSuperview() }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        guard let c = coordinator, !c.offsets.isEmpty else { return }
        for change in c.changesInViewport(pane) {
            let r = c.rect(change, pane)
            let resolved = pane == 1 ? change.isResolved : (pane == 0 ? change.oursState : change.theirsState) != .pending
            if !resolved { c.color(change).withAlphaComponent(0.58).setFill(); r.intersection(bounds).fill() }
        }
        removeAllToolTips()
        blameRects.removeAll(keepingCapacity: true)
        if blameWidth > 0 {
            GitBlamePalette.background(for: nil).setFill()
            NSRect(x: blameOrigin, y: 0, width: blameWidth, height: bounds.height).fill()
        }
        guard c.settings.showLineNumbers || blameWidth > 0 else { return }
        let text = c.texts[pane], scroll = c.scrolls[pane]
        for line in c.viewportLines(pane) {
            let offset = c.offsets[pane][line]
            guard !text.isFolded(offset) else { continue }
            let y = c.documentY(offset, pane) - scroll.contentView.bounds.minY
            if blameWidth > 0, let annotation = blameLines[line + 1] {
                drawBlame(annotation, at: y, rowHeight: ceil(c.parent.fontSize * 1.5))
            }
            guard c.settings.showLineNumbers else { continue }
            let label = "\(line + 1)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: GitMergeAppearance.codeFont(max(10, c.parent.fontSize - 1)), .foregroundColor: NSColor.secondaryLabelColor]
            let width = label.size(withAttributes: attributes).width
            let lineWidth = bounds.width - blameWidth
            let x = lineGutterOrigin + (pane == 0 ? lineWidth - width - 5 : (pane == 1 ? lineWidth - width - 8 : 18 - width))
            label.draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
        }
    }

    private func drawBlame(_ annotation: GitBlameLine, at y: CGFloat, rowHeight: CGFloat) {
        let row = NSRect(x: blameOrigin, y: y, width: blameWidth, height: rowHeight)
        let visible = row.intersection(bounds)
        guard !visible.isEmpty else { return }
        let level = annotation.isUncommitted ? nil : blameColorScale.level(for: annotation.authoredAt)
        GitBlamePalette.background(for: level).setFill()
        visible.fill()

        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: annotation.isUncommitted ? NSColor.secondaryLabelColor : GitBlamePalette.foreground(for: level),
            .paragraphStyle: paragraph
        ]
        let date = annotation.isUncommitted ? "" : annotation.authoredAt.map(GitBlamePalette.dateFormatter.string(from:)) ?? ""
        let textY = y + max(0, (rowHeight - 14) / 2)
        (date as NSString).draw(in: NSRect(x: blameOrigin + 6, y: textY, width: 66, height: 14), withAttributes: attributes)
        let author = annotation.isUncommitted ? "未提交" : annotation.author
        (author as NSString).draw(in: NSRect(x: blameOrigin + 76, y: textY, width: max(0, blameWidth - 82), height: 14), withAttributes: attributes)
        blameRects[annotation.lineNumber] = visible
        addToolTip(visible, owner: self, userData: nil)
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag,
                    point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        guard let line = blameRects.first(where: { $0.value.contains(point) })?.key,
              let blame = blameLines[line] else { return "" }
        return GitBlamePalette.detailText(hash: blame.commitHash, author: blame.author, email: blame.authorEmail,
                                          date: blame.authoredAt, message: blame.message, isUncommitted: blame.isUncommitted)
    }

}

@MainActor final class MergeChangeDivider: NSView {
    let side: Int
    weak var coordinator: GitMergeTextPanes.Coordinator?
    override var isFlipped: Bool { true }
    init(side: Int) { self.side = side; super.init(frame: .zero); wantsLayer = true; layer?.masksToBounds = true }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill(); bounds.fill()
        guard let c = coordinator else { return }
        let sourcePane = side == 0 ? 0 : 1, targetPane = side == 0 ? 1 : 2
        let sourceChanges = c.changesInViewport(sourcePane)
        let sourceIDs = Set(sourceChanges.map(\.id))
        let candidates = sourceChanges + c.changesInViewport(targetPane).filter { !sourceIDs.contains($0.id) }
        for change in candidates {
            let source = c.rect(change, sourcePane), target = c.rect(change, targetPane)
            guard min(source.minY, target.minY) < bounds.height, max(source.maxY, target.maxY) > 0 else { continue }
            let resolved = side == 0 ? change.oursState != .pending : change.theirsState != .pending
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: source.minY))
            path.curve(to: NSPoint(x: bounds.width, y: target.minY), controlPoint1: NSPoint(x: bounds.width * 0.4, y: source.minY), controlPoint2: NSPoint(x: bounds.width * 0.6, y: target.minY))
            path.line(to: NSPoint(x: bounds.width, y: target.maxY))
            path.curve(to: NSPoint(x: 0, y: source.maxY), controlPoint1: NSPoint(x: bounds.width * 0.6, y: target.maxY), controlPoint2: NSPoint(x: bounds.width * 0.4, y: source.maxY))
            path.close()
            c.color(change).withAlphaComponent(resolved ? 0.12 : 0.6).setFill(); path.fill()
        }
    }
}

@MainActor final class MergeGutterButton: NSButton {
    var handler: ((NSEvent.ModifierFlags) -> Void)?
    init() {
        super.init(frame: .zero); isBordered = false; imagePosition = .imageOnly
        setButtonType(.momentaryChange); bezelStyle = .regularSquare
        target = self; action = #selector(invoke)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func invoke() { handler?(NSApp.currentEvent?.modifierFlags ?? []) }
    override func rightMouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { handler?(event.modifierFlags) } else { super.rightMouseDown(with: event) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

@MainActor final class MergeMenuItem: NSMenuItem {
    let handler: @MainActor () -> Void
    init(title: String, enabled: Bool, action: @escaping @MainActor () -> Void) {
        handler = action; super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self; isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { handler() }
}

@MainActor
final class MergePaneDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
struct MergeTemporaryHighlight {
    let key: NSAttributedString.Key
    private var applied: NSRange?
    private var dirty = true

    init(key: NSAttributedString.Key) { self.key = key }

    mutating func invalidate() { dirty = true }

    mutating func update(covering range: NSRange, length: Int, layout: NSLayoutManager, apply: () -> Void) {
        guard dirty || range != applied else { return }
        if dirty {
            if length > 0 { layout.removeTemporaryAttribute(key, forCharacterRange: NSRange(location: 0, length: length)) }
        } else if let applied, applied.length > 0 {
            layout.removeTemporaryAttribute(key, forCharacterRange: applied)
        }
        apply()
        applied = range
        dirty = false
    }
}

@MainActor final class MergeCodeTextView: NSTextView {
    private static let wholeLinesType = NSPasteboard.PasteboardType("com.repodesk.merge.whole-lines")
    private static let indentationWidth = 4
    var mergeUndoManager: UndoManager?
    var compositionEnded: (() -> Void)?
    var contextMenu: ((NSEvent) -> NSMenu?)?
    var navigate: (Int) -> Void = { _ in }
    weak var mergeCoordinator: GitMergeTextPanes.Coordinator?
    var mergePane = 0
    var bandColors: [Int: NSColor] = [:]
    var foldMarkers: [(Int, Int)] = []
    var foldedOffsets = IndexSet()
    var expandFold: () -> Void = {}
    var showIndentGuides = false
    var rowHeight: CGFloat = 20
    var syntax = GitMergeSyntax.Plan()
    var syntaxHighlight = MergeTemporaryHighlight(key: .foregroundColor)
    var differenceHighlight = MergeTemporaryHighlight(key: .backgroundColor)
    private var lineCount = 1
    private var longestLine = 0
    private var measuredSize: NSSize?
    private var wrapWidth: CGFloat?
    private var wrapping: Bool { wrapWidth != nil }
    var usesFixedRows: Bool { !wrapping && foldMarkers.isEmpty }
    override var undoManager: UndoManager? { mergeUndoManager }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?(event) ?? super.menu(for: event) }
    override func unmarkText() {
        let composing = hasMarkedText(); super.unmarkText()
        if composing { DispatchQueue.main.async { [weak self] in self?.compositionEnded?() } }
    }
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let composing = hasMarkedText(); super.insertText(insertString, replacementRange: replacementRange)
        if composing { DispatchQueue.main.async { [weak self] in self?.compositionEnded?() } }
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        let types = super.writablePasteboardTypes
        let selection = selectedRange()
        guard mergePane != 1, selection.length > 0 else { return types }
        let source = string as NSString
        let firstLine = source.lineRange(for: NSRange(location: selection.location, length: 0))
        let selectionEnd = NSMaxRange(selection)
        var lastLineEnd = 0
        var lastContentEnd = 0
        source.getLineStart(nil, end: &lastLineEnd, contentsEnd: &lastContentEnd,
                            for: NSRange(location: selectionEnd - 1, length: 0))
        guard selection.location == firstLine.location,
              selectionEnd == lastLineEnd || selectionEnd == lastContentEnd else { return types }
        return types + [Self.wholeLinesType]
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == Self.wholeLinesType { return pasteboard.setString("1", forType: type) }
        return super.writeSelection(to: pasteboard, type: type)
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard mergePane == 1, isEditable, type == .string,
              pasteboard.string(forType: Self.wholeLinesType) == "1",
              let code = pasteboard.string(forType: .string), !code.isEmpty else {
            return super.readSelection(from: pasteboard, type: type)
        }
        pasteWholeLines(code)
        return true
    }

    func pasteWholeLines(_ code: String) {
        let selection = selectedRange()
        guard selection.length == 0 else { insertText(code, replacementRange: selection); return }
        let source = string as NSString
        var lineStart = 0
        var lineEnd = 0
        var contentEnd = 0
        source.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentEnd, for: selection)
        let prefix = NSRange(location: lineStart, length: selection.location - lineStart)
        guard source.rangeOfCharacter(from: .whitespaces.inverted, range: prefix).location == NSNotFound else {
            insertText(code, replacementRange: selection)
            return
        }
        var insertion = code
        // The clipboard may end at the last code character. Keep the
        // destination line, including any indentation, on its own row.
        if lineStart < source.length, code.last?.isNewline != true {
            if lineEnd == contentEnd, lineStart > 0 {
                source.getLineStart(nil, end: &lineEnd, contentsEnd: &contentEnd,
                                    for: NSRange(location: lineStart - 1, length: 0))
            }
            insertion += lineEnd > contentEnd
                ? source.substring(with: NSRange(location: contentEnd, length: lineEnd - contentEnd)) : "\n"
        }
        insertText(insertion, replacementRange: NSRange(location: lineStart, length: 0))
    }

    override func insertTab(_ sender: Any?) {
        let selection = selectedRange()
        guard mergePane == 1, isEditable, !hasMarkedText(), selection.length > 0 else {
            super.insertTab(sender)
            return
        }
        let source = string as NSString
        let selectionEnd = NSMaxRange(selection)
        let start = source.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let indentation = String(repeating: " ", count: Self.indentationWidth)
        var pieces: [String] = []
        var offset = start
        while offset < selectionEnd {
            let line = source.lineRange(for: NSRange(location: offset, length: 0))
            let end = min(selectionEnd, NSMaxRange(line))
            pieces.append(indentation + source.substring(with: NSRange(location: offset, length: end - offset)))
            offset = end
        }
        let replacementRange = NSRange(location: start, length: selectionEnd - start)
        let replacement = pieces.joined()
        guard shouldChangeText(in: replacementRange, replacementString: replacement), let storage = textStorage else { return }
        storage.replaceCharacters(in: replacementRange, with: replacement)
        didChangeText()
        setSelectedRange(NSRange(location: selection.location + Self.indentationWidth,
                                 length: selection.length + Self.indentationWidth * (pieces.count - 1)))
    }

    func refreshVisibleRows() {
        let viewport = visibleRect
        guard !viewport.isEmpty, let layout = layoutManager, let container = textContainer else { return }
        let origin = textContainerOrigin
        let containerRect = NSRect(x: 0, y: max(0, viewport.minY - origin.y),
                                   width: max(1, viewport.maxX - origin.x), height: viewport.height)
        layout.ensureLayout(forBoundingRect: containerRect, in: container)
        setNeedsDisplay(viewport)
    }

    func invalidateDocumentSize() { measuredSize = nil }

    func replaceText(with source: String, attributes: [NSAttributedString.Key: Any], isInitial: Bool) -> GitMergeResultEdit? {
        guard let storage = textStorage else { return nil }
        if isInitial {
            storage.setAttributedString(NSAttributedString(string: source, attributes: attributes))
            return nil
        }
        guard let edit = GitMergeResultEdit(from: string, to: source) else { return nil }
        let selection = selectedRange()
        let replacement = (source as NSString).substring(with: edit.replacement)
        storage.replaceCharacters(in: edit.original, with: NSAttributedString(string: replacement, attributes: attributes))
        let start = min(selection.location, storage.length)
        setSelectedRange(NSRange(location: start, length: min(selection.length, storage.length - start)))
        return edit
    }

    func updateLineMetrics(_ offsets: [Int], length: Int) {
        lineCount = offsets.count
        var previous = 0
        longestLine = 0
        for offset in offsets {
            longestLine = max(longestLine, offset - previous)
            previous = offset
        }
        longestLine = max(longestLine, length - previous)
        invalidateDocumentSize()
    }

    func isFolded(_ offset: Int) -> Bool { foldedOffsets.contains(offset) }

    func hasLaidOut(_ offset: Int) -> Bool {
        guard let layout = layoutManager else { return false }
        return offset < layout.firstUnlaidCharacterIndex() || offset == textStorage?.length && layout.extraLineFragmentRect.height > 0
    }

    func fitDocument(wrap: Bool, deferWrapping: Bool) {
        guard let layout = layoutManager, let container = textContainer else { return }
        let viewport = enclosingScrollView?.contentView.bounds.size ?? .zero
        let desiredWidth = wrap ? max(1, viewport.width - textContainerInset.width * 2) : nil
        if !deferWrapping {
            // Wrapped lines have no fixed position after a width change. Let
            // TextKit lay out the requested region without filling its prefix.
            let sparseLayout = wrap && foldMarkers.isEmpty
            if layout.allowsNonContiguousLayout != sparseLayout {
                layout.allowsNonContiguousLayout = sparseLayout
            }
        }
        if !deferWrapping, desiredWidth != wrapWidth {
            wrapWidth = desiredWidth
            container.containerSize = NSSize(width: wrapWidth ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            invalidateDocumentSize()
        }
        let inset = textContainerInset
        let used = layout.usedRect(for: container)
        let laidHeight = ceil(max(used.maxY, layout.extraLineFragmentRect.maxY))
        let natural: NSSize
        if wrapping {
            let length = max(1, textStorage?.length ?? 0)
            let progress = min(1, CGFloat(layout.firstUnlaidCharacterIndex()) / CGFloat(length))
            let rowEstimate = CGFloat(lineCount - max(0, offsetsHiddenLineCount)) * rowHeight
            // Keep the scroll extent usable while TextKit lays out the visible prefix.
            let height = progress >= 1 ? laidHeight : laidHeight + (1 - progress) * max(rowEstimate, viewport.height)
            natural = NSSize(width: viewport.width, height: height + inset.height * 2 + 2)
        } else if usesFixedRows {
            let base: NSSize
            if let measuredSize {
                base = measuredSize
            } else {
                let advance = (" " as NSString).size(withAttributes: [.font: font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)]).width
                base = NSSize(width: CGFloat(longestLine) * advance, height: CGFloat(lineCount) * rowHeight)
                measuredSize = base
            }
            let length = textStorage?.length ?? 0
            let complete = layout.firstUnlaidCharacterIndex() >= length
            let width = complete ? used.maxX : max(base.width, used.maxX)
            natural = NSSize(width: width + inset.width * 2 + 4,
                             height: max(base.height, laidHeight) + inset.height * 2 + 2)
        } else {
            if measuredSize == nil {
                layout.ensureLayout(for: container)
                let area = layout.usedRect(for: container)
                measuredSize = NSSize(width: ceil(area.maxX) + inset.width * 2 + 4,
                                      height: ceil(max(area.maxY, layout.extraLineFragmentRect.maxY)) + inset.height * 2 + 2)
            }
            natural = measuredSize ?? .zero
        }
        let size = NSSize(width: wrapping ? viewport.width : max(viewport.width, natural.width),
                          height: max(viewport.height, natural.height))
        if let documentView = enclosingScrollView?.documentView, documentView.frame.size != size {
            documentView.setFrameSize(size)
        }
        // A TextKit frame change may relayout its whole storage, even when the
        // scroll extent changes by just one row. Keep capacity in the text view.
        func capacity(_ required: CGFloat, current: CGFloat, step: CGFloat) -> CGFloat {
            if current >= required, current - required <= step * 2 { return current }
            return ceil((required + step / 4) / step) * step
        }
        let padded = NSSize(width: capacity(size.width, current: frame.width, step: 512),
                            height: capacity(size.height, current: frame.height, step: 4_096))
        if frame.size != padded { setFrameSize(padded) }
    }

    private var offsetsHiddenLineCount: Int { foldMarkers.reduce(0) { $0 + max(0, $1.1 - 1) } }

    func laidOutY(_ offset: Int) -> CGFloat {
        guard let layout = layoutManager, let storage = textStorage else { return 0 }
        let clamped = min(offset, storage.length)
        guard storage.length > 0 else { return textContainerInset.height }
        let position = min(clamped, storage.length - 1)
        let glyph = layout.glyphIndexForCharacter(at: position)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        if clamped == storage.length {
            let extra = layout.extraLineFragmentRect
            return (extra.height > 0 ? extra.minY : line.maxY) + textContainerInset.height
        }
        return line.minY + textContainerInset.height
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let layout = layoutManager, let container = textContainer else { return }
        if let mergeCoordinator {
            for change in mergeCoordinator.changesInViewport(mergePane) {
                let range = mergeCoordinator.range(change, mergePane)
                guard let color = bandColors[change.id] else { continue }
                let y = mergeCoordinator.documentY(range.start, mergePane)
                let end = mergeCoordinator.documentY(range.end, mergePane)
                let height = range.length == 0 ? 1 : max(end - y, rowHeight)
                color.setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: height).intersection(rect).fill()
            }
        }
        if showIndentGuides, let font {
            NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
            let advance = (" " as NSString).size(withAttributes: [.font: font]).width
            let source = string as NSString
            let visibleGlyphs = layout.glyphRange(forBoundingRect: visibleRect, in: container)
            let chars = layout.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
            var offset = source.lineRange(for: NSRange(location: min(chars.location, source.length), length: 0)).location
            while offset < min(source.length, NSMaxRange(chars)) {
                let line = source.lineRange(for: NSRange(location: offset, length: 0))
                let content = source.substring(with: line)
                let spaces = content.prefix { $0 == " " }.count
                let glyph = layout.glyphRange(forCharacterRange: NSRange(location: offset, length: 0), actualCharacterRange: nil).location
                if glyph < layout.numberOfGlyphs {
                    let row = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    let width = Self.indentationWidth
                    if spaces >= width { for indent in stride(from: width, through: spaces, by: width) {
                        let x = textContainerInset.width + CGFloat(indent) * advance
                        let path = NSBezierPath(); path.lineWidth = 0.5; path.move(to: NSPoint(x: x, y: row.minY + textContainerInset.height)); path.line(to: NSPoint(x: x, y: row.maxY + textContainerInset.height)); path.stroke()
                    } }
                }
                guard NSMaxRange(line) > offset else { break }; offset = NSMaxRange(line)
            }
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let layout = layoutManager else { return }
        for (offset, count) in foldMarkers {
            let glyph = layout.glyphRange(forCharacterRange: NSRange(location: offset, length: 0), actualCharacterRange: nil).location
            guard glyph < layout.numberOfGlyphs else { continue }
            let y = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + textContainerInset.height
            ("⋯ \(count) lines" as NSString).draw(at: NSPoint(x: textContainerInset.width, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        }
    }
    override func mouseDown(with event: NSEvent) {
        if let layout = layoutManager {
            let point = convert(event.locationInWindow, from: nil)
            for (offset, _) in foldMarkers {
                let glyph = layout.glyphRange(forCharacterRange: NSRange(location: offset, length: 0), actualCharacterRange: nil).location
                if glyph < layout.numberOfGlyphs {
                    let row = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                    if point.y >= row.minY + textContainerInset.height && point.y < row.minY + textContainerInset.height + 20 {
                        expandFold(); return
                    }
                }
            }
        }
        super.mouseDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if !hasMarkedText(), event.keyCode == 98, flags.isEmpty || flags == .shift { navigate(flags.contains(.shift) ? -1 : 1); return true }
        if isEditable, !hasMarkedText(), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if flags == .command { mergeUndoManager?.undo(); return true }
            if flags == [.command, .shift] { mergeUndoManager?.redo(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}
