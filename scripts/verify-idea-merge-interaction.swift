import AppKit
import SwiftUI
@testable import RepoDesk

private struct MergeInteractionFailure: Error { let message: String }

@main @MainActor
enum VerifyIdeaMergeInteraction {
    static func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw MergeInteractionFailure(message: message) } }
    static func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        view.layoutSubtreeIfNeeded()
    }
    static func waitUntil(_ view: NSView, _ message: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            settle(view)
        }
        try require(predicate(), message)
    }

    static func runPreview() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.run()
    }

    static func verifyLargeFile() async throws {
        let prefix = (0..<2_250).map { "    // Document context \($0) 每行都可以正常滚动和编辑\n" }.joined()
        let suffix = (0..<4_250).map { "    // Unchanged trailing context \($0)\n" }.joined()
        let copiedCode = "    /** 部门路径 */\n\n    @PropType(KEYWORD)\n    private String creatorWeworkDeptPath;"
        let base = "class Orders {\n" + prefix + "    String order = \"base\";\n" + suffix + "}\n"
        let ours = base.replacingOccurrences(of: "\"base\"", with: "\"local\"")
        let theirs = base.replacingOccurrences(of: "\"base\";", with: "\"incoming\";\n" + copiedCode)
        let document = GitThreeWayMergeDocument(base: base, ours: ours, theirs: theirs, automaticallyApply: false)
        guard let conflict = document.changes.first(where: \.isConflict) else {
            throw MergeInteractionFailure(message: "Large document fixture did not produce a conflict")
        }
        var file = GitConflictFile(path: "Orders.java", ours: ours, theirs: theirs, result: base, isResolved: false, base: base)
        file.mergeDocument = document
        let host = NSHostingController(rootView: MergeConflictEditorSheet(
            file: file, yoursBranch: "test", theirsBranch: "incoming", fontSize: 13, apply: { _ in true }
        ))
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1440, height: 820),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0.01
        window.contentViewController = host
        window.orderBack(nil)
        defer { window.contentViewController = nil; window.close() }
        func render() { host.view.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        settle(host.view)
        guard let canvas = descendants(host.view).compactMap({ $0 as? MergeCanvasView }).first,
              let coordinator = canvas.coordinator else { throw MergeInteractionFailure(message: "Large document canvas missing") }
        let text = coordinator.texts[1]
        let state = coordinator.parent.state
        let range = NSRange(location: conflict.resultRange.start + 4, length: 1)
        let source = base as NSString
        let selectedLines = source.lineRange(for: conflict.resultRange.nsRange)
        let firstLine = source.lineRange(for: NSRange(location: selectedLines.location, length: 0))
        let secondLine = source.lineRange(for: NSRange(location: NSMaxRange(firstLine), length: 0))
        let resultScroll = coordinator.scrolls[1]
        resultScroll.contentView.scroll(to: NSPoint(x: 0, y: text.laidOutY(firstLine.location) - 3 * text.rowHeight))
        resultScroll.reflectScrolledClipView(resultScroll.contentView)
        render()

        let right = coordinator.texts[2]
        let copiedRange = (theirs as NSString).range(of: copiedCode)
        right.setSelectedRange(NSRange(location: copiedRange.location, length: copiedRange.length - 1))
        let partialTypes = right.writablePasteboardTypes
        right.setSelectedRange(copiedRange)
        try require(right.writablePasteboardTypes.count == partialTypes.count + 1,
                    "The clipboard did not distinguish complete source lines from selected characters")
        let firstLineY = text.laidOutY(firstLine.location)
        text.setSelectedRange(NSRange(location: firstLine.location + 4, length: 0))
        text.pasteWholeLines(copiedCode)
        let inserted = copiedCode + "\n"
        let expected = source.replacingCharacters(in: NSRange(location: firstLine.location, length: 0), with: inserted)
        try require(text.string == expected && state.document.result == expected,
                    "Pasting complete lines changed a blank line or joined or replaced existing code")
        let movedLine = firstLine.location + inserted.utf16.count
        try require(text.hasLaidOut(movedLine) && abs(text.laidOutY(movedLine) - firstLineY - 4 * text.rowHeight) < 1,
                    "The original line did not move down immediately after pasting")
        state.undoManager.undo()
        settle(host.view)
        try require(state.document == document, "Undo did not restore the result after pasting")

        let targetSelection = NSRange(location: firstLine.location + 4, length: 6)
        text.setSelectedRange(targetSelection)
        text.pasteWholeLines(copiedCode)
        let replaced = source.replacingCharacters(in: targetSelection, with: copiedCode)
        try require(text.string == replaced && state.document.result == replaced, "Paste changed text outside the selection")
        state.undoManager.undo()
        settle(host.view)

        let nextLineY = text.laidOutY(secondLine.location)
        let caret = NSRange(location: firstLine.location, length: 0)
        text.setSelectedRange(caret)
        text.insertNewline(nil)
        let expectedNewline = source.replacingCharacters(in: caret, with: "\n")
        try require(text.string == expectedNewline && state.document.result == expectedNewline,
                    "Adding a blank line changed existing code")
        try require(text.hasLaidOut(secondLine.location + 1)
                    && abs(text.laidOutY(secondLine.location + 1) - nextLineY - text.rowHeight) < 1,
                    "The following line did not move down immediately after Return")
        state.undoManager.undo()
        settle(host.view)

        let selection = NSRange(location: firstLine.location + 7, length: NSMaxRange(secondLine) - firstLine.location - 7)
        text.setSelectedRange(selection)
        text.insertTab(nil)
        let indented = NSMutableString(string: base)
        indented.insert("    ", at: secondLine.location)
        indented.insert("    ", at: firstLine.location)
        try require(text.string == indented as String && state.document.result == indented as String,
                    "Tab replaced selected code or indented the line after the selection")
        try require(text.selectedRange() == NSRange(location: selection.location + 4, length: selection.length + 4),
                    "Tab lost the selection for repeated indentation")
        state.undoManager.undo()
        settle(host.view)
        try require(text.string == base && state.document == document, "Undo did not restore the result after indenting")

        var inputTimes: [Double] = []
        for index in 0..<12 {
            let value = index.isMultiple(of: 2) ? "x" : "y"
            let start = DispatchTime.now()
            text.insertText(value, replacementRange: range)
            render()
            inputTimes.append(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
            try require((state.document.result as NSString).substring(with: range) == value, "Native edit did not update the merge result")
        }
        try require(inputTimes.sorted()[inputTimes.count / 2] < 250, "Large merge editor exceeded 250 ms per keystroke: \(inputTimes)")
        state.change { $0 = document }
        settle(host.view)
        coordinator.perform(conflict.id, pane: 0, action: "Accept")
        try require(text.string == ours && state.document.result == ours, "Large document accepted the wrong text")
        state.undoManager.undo()
        settle(host.view)
        try require(text.string == base && state.document == document, "Large document undo did not restore text and conflict state")

        text.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
        try require(text.hasMarkedText() && state.document.result == base, "Provisional IME text reached the model")
        text.insertText("中", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitUntil(host.view, "Committed IME text did not reach the model") {
            state.document.result == (base as NSString).replacingCharacters(in: range, with: "中")
        }
        try require(coordinator.texts[0].string == ours && coordinator.texts[2].string == theirs, "Editing Result changed a source pane")

        coordinator.settings.softWrap = true
        settle(host.view)
        guard let wrapWidth = text.textContainer?.containerSize.width else {
            throw MergeInteractionFailure(message: "Soft wrap text container missing")
        }
        try require(wrapWidth < canvas.bounds.width, "Soft wrap did not configure the text container")
        let anchor = coordinator.viewportLines(1).lowerBound
        canvas.viewWillStartLiveResize()
        let widthBefore = canvas.bounds.width
        window.setContentSize(NSSize(width: 1200, height: 760))
        host.view.frame.size = NSSize(width: 1200, height: 760)
        render()
        try require(canvas.bounds.width != widthBefore && text.textContainer?.containerSize.width == wrapWidth,
                    "Dragging reflowed wrapped text or failed to resize the panes")
        canvas.viewDidEndLiveResize()
        settle(host.view)
        try require(text.textContainer?.containerSize.width != wrapWidth, "Wrapping did not catch up after resizing")
        try require(abs(coordinator.viewportLines(1).lowerBound - anchor) <= 2, "Wrapped resizing lost the visible line")
        print("Large merge interaction passed (6,500 lines, whole-line paste, immediate layout, selection indent, acceptance, undo, IME and deferred soft wrap)")
    }

    static func main() async throws {
        _ = NSApplication.shared
        let preview = !CommandLine.arguments.contains("--verify")
        NSApp.setActivationPolicy(preview ? .regular : .accessory)
        NSApp.finishLaunching()
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["REPODESK_PROJECT_DIR"] ?? FileManager.default.currentDirectoryPath)
        GitMergeAppearance.registerFonts(in: root.appendingPathComponent("Support/Resources/MergeFonts"))
        let common = (0..<7).map { "    // shared line \($0)\n" }.joined()
        let tail = (0..<600).map { "    // unchanged tail \($0)\n" }.joined()
        let base = "class Orders {\n" + common + "    String first = \"base-one\";\n" + common + "    String second = \"base-two\";\n" + common + "    void unchanged() {}\n" + tail + "}\n"
        let ours = base.replacingOccurrences(of: "base-one", with: "left-one").replacingOccurrences(of: "base-two", with: "left-two").replacingOccurrences(of: "void unchanged() {}", with: "void unchanged() {}\n    void leftOnly() {}")
        let theirs = base.replacingOccurrences(of: "base-one", with: "right-one").replacingOccurrences(of: "base-two", with: "right-two")
        let initial = GitThreeWayMergeDocument(base: base, ours: ours, theirs: theirs, automaticallyApply: false)
        var file = GitConflictFile(path: "Orders.java", ours: ours, theirs: theirs, result: base, isResolved: false, base: base)
        file.mergeDocument = initial
        var requests: [Bool] = []
        let controller = NSHostingController(rootView: MergeConflictEditorSheet(
            file: file, yoursBranch: "test", theirsBranch: "incoming", fontSize: 13, apply: { _ in true },
            loadBlame: { result, includeSources in
                requests.append(includeSources)
                let author = result.contains("right-one") ? "Incoming Author" : "Base Author"
                func line(_ author: String) -> GitBlameLine {
                    GitBlameLine(lineNumber: 9, commitHash: String(repeating: "a", count: 40),
                                 author: author, authoredAt: Date(timeIntervalSince1970: 1_700_000_000))
                }
                return GitMergeConflictBlame(yours: includeSources ? [9: line("Local Author")] : [:],
                                             result: [9: line(author)],
                                             theirs: includeSources ? [9: line("Incoming Author")] : [:])
            }
        ))
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1440, height: 820), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Merge Orders.java — IDEA interaction verification"
        window.isReleasedWhenClosed = false
        window.alphaValue = preview ? 1 : 0.01
        window.contentViewController = controller
        if preview { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        let host = controller.view
        settle(host)
        guard let canvas = descendants(host).compactMap({ $0 as? MergeCanvasView }).first,
              let coordinator = canvas.coordinator else { throw MergeInteractionFailure(message: "Native merge canvas missing") }
        let state = coordinator.parent.state
        let conflicts = state.document.changes.filter(\.isConflict).map(\.id)
        try require(conflicts.count == 2, "Verification fixture must contain two separate conflicts")
        let first = conflicts[0], second = conflicts[1]
        func button(_ id: Int, _ pane: Int, _ operation: String) -> NSButton? {
            descendants(canvas).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "RepoDesk.MergeConflictEditor.Block.\(id).\(pane).\(operation)" }
        }
        try require(button(first, 0, "Accept") != nil && button(first, 2, "Accept") != nil && button(first, 0, "Ignore") != nil,
                    "Visible conflict is missing block-local arrows/ignore actions")
        try require(canvas.layer?.masksToBounds == true && coordinator.scrolls.allSatisfy { $0.layer?.masksToBounds == true }, "Native editing area must clip document painting")
        try require(canvas.frame.height < host.bounds.height - 80, "Document displaced toolbar/footer")
        for scroll in coordinator.scrolls { try require(canvas.bounds.insetBy(dx: -0.5, dy: -0.5).contains(scroll.frame), "A pane escapes the editing viewport") }
        let menuTitles = ["Accept Left Side", "Accept Right Side", "Resolve using Left", "Resolve using Right", "Ignore Left Side", "Ignore Right Side", "Resolve Simple Conflicts", "Ignore", "Reset Change"]
        let text = coordinator.texts[1]
        let position = text.convert(NSPoint(x: 10, y: coordinator.documentY(state.document.changes.first { $0.id == first }!.resultRange.start, 1) + 2), to: nil)
        let event = NSEvent.mouseEvent(with: .rightMouseDown, location: position, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        let menu = text.menu(for: event)!
        try require(Array(menu.items.prefix(9).map(\.title)) == menuTitles, "Result context menu differs from the IDEA action order")
        button(first, 0, "Accept")!.performClick(nil); settle(host)
        try require(state.document.result.contains("left-one") && !state.document.result.contains("right-one"), "Left gutter arrow applied wrong content")
        try require(button(first, 0, "Accept") == nil && button(first, 2, "Accept") != nil, "Accepting one side must remove only that side's actions")
        try require(state.document.unresolvedIDs.contains(first), "A single side incorrectly resolved both alternatives")
        let afterFirst = state.document
        let viewportBeforeAction = coordinator.scrolls.map { $0.contentView.bounds.minY }
        button(second, 2, "Accept")!.performClick(nil); settle(host)
        try require(zip(coordinator.scrolls, viewportBeforeAction).allSatisfy { abs($0.0.contentView.bounds.minY - $0.1) < 1 }, "Clicking an already visible gutter action jumped the viewport")
        try require(state.document.result.contains("right-two") && state.document.result.contains("left-one"), "A non-selected block action affected the selected block")
        state.undoManager.undo(); settle(host)
        try require(state.document == afterFirst && button(second, 2, "Accept") != nil, "Undo did not restore text and gutter actions")
        state.undoManager.redo(); settle(host)
        button(second, 0, "Ignore")!.performClick(nil); settle(host)
        try require(!state.document.unresolvedIDs.contains(second) && state.document.result.contains("right-two"), "Ignore discarded accepted text or left the decision pending")
        for scroll in coordinator.scrolls { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
        settle(host)
        let controlClick = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
        button(first, 2, "Accept")!.rightMouseDown(with: controlClick); settle(host)
        try require(!state.document.unresolvedIDs.contains(first) && state.document.result.contains("left-one") && state.document.result.contains("right-one"), "Ctrl+Click after accepting one side did not append and resolve the conflict")
        try require(coordinator.texts[0].string == ours && coordinator.texts[2].string == theirs, "Gutter actions modified source documents")
        state.change { $0.applyNonConflicting() }; settle(host)
        try require(state.document.unresolvedIDs.isEmpty, "Non-conflicting batch did not finish remaining changes")
        state.change { $0 = initial }; state.undoManager.removeAllActions(); settle(host)
        for scroll in coordinator.scrolls { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
        settle(host)
        let left = coordinator.scrolls[0]
        left.contentView.scroll(to: NSPoint(x: 0, y: 1300)); left.reflectScrolledClipView(left.contentView); settle(host)
        try require(button(first, 0, "Accept") == nil, "Offscreen block actions did not leave the viewport")
        left.contentView.scroll(to: .zero); left.reflectScrolledClipView(left.contentView); settle(host)
        try require(button(first, 0, "Accept") != nil, "Block actions did not return after scrolling")
        for size in [NSSize(width: 1100, height: 600), NSSize(width: 1800, height: 1000), NSSize(width: 1440, height: 820)] {
            window.setContentSize(size); host.frame.size = size; settle(host)
            try require(canvas.frame.height < size.height - 80, "Resizing allowed the document to overlap controls")
            for scroll in coordinator.scrolls { try require(canvas.bounds.insetBy(dx: -0.5, dy: -0.5).contains(scroll.frame), "Resizing detached a pane from the clipping region: pane=\(scroll.frame), canvas=\(canvas.bounds), host=\(host.bounds), requested=\(size)") }
        }
        let settings = coordinator.settings
        settings.showLineNumbers = false; settle(host)
        try require(coordinator.gutters[0].frame.width == 44 && coordinator.gutters[1].frame.width == 16, "Settings did not update native line-number layout")
        settings.showLineNumbers = true; settings.softWrap = true; settings.showWhitespaces = true; settle(host)
        try require(coordinator.texts[1].layoutManager?.showsInvisibleCharacters == true, "Whitespace setting did not reach the native document")
        settings.softWrap = false; settings.showWhitespaces = false; settle(host)
        func toggleBlame(_ pane: Int, expected: NSControl.StateValue) throws {
            guard let item = coordinator.gutters[pane].menu(for: event)?.items.first,
                  let action = item.action else { throw MergeInteractionFailure(message: "Line gutter has no Blame menu") }
            try require(item.title == "Annotate with Git Blame" && item.state == expected, "Blame menu has the wrong checked state")
            try require(NSApp.sendAction(action, to: item.target, from: item), "Blame toggle did not dispatch")
        }
        try toggleBlame(2, expected: .off)
        try await waitUntil(host, "Three inline annotations did not load") {
            coordinator.gutters.map { $0.blameLines[9]?.author } == ["Local Author", "Base Author", "Incoming Author"]
        }
        try require(requests == [true] && coordinator.gutters.allSatisfy { $0.blameWidth > 0 },
                    "Opening Blame did not load the three panes together")
        try require(coordinator.texts[1].isEditable, "Blame disabled editing the Result")
        button(first, 2, "Accept")!.performClick(nil)
        try require(coordinator.gutters[1].blameLines.isEmpty && !coordinator.gutters[0].blameLines.isEmpty,
                    "Result displayed stale annotations or discarded source annotations")
        try await waitUntil(host, "Blame did not refresh after accepting the incoming line") {
            coordinator.gutters[1].blameLines[9]?.author == "Incoming Author"
        }
        state.undoManager.undo()
        try await waitUntil(host, "Blame did not refresh after undo") {
            coordinator.gutters[1].blameLines[9]?.author == "Base Author"
        }
        try require(requests == [true, false, false], "Result refresh queried source histories again")
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let output = root.appendingPathComponent("build/idea-merge-parity.png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: output, options: .atomic)
        }
        try toggleBlame(0, expected: .on)
        try await waitUntil(host, "Closing Blame did not hide all three annotations") {
            coordinator.gutters.allSatisfy { $0.blameWidth == 0 && $0.blameLines.isEmpty }
        }
        print("Inline merge Blame passed (three-pane toggle, incoming attribution, stale result protection and undo refresh)")
        print("IDEA merge interaction passed (block-local actions, independent selection, Ctrl+Click, undo/redo, source immutability, context menu, scroll and viewport clipping)")
        if preview { runPreview() }
        else {
            window.contentViewController = nil
            window.close()
            try await verifyLargeFile()
        }
    }
}
