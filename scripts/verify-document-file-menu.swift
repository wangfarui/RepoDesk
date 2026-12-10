import AppKit
import SwiftUI
@testable import RepoDesk

// Exercise the rendered title's native menu and actions without requiring a screen.
@main
@MainActor
enum VerifyDocumentFileMenu {
    static func main() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepoDeskTitleMenu-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("docs")
        let file = directory.appendingPathComponent("active.md")
        let source = root.appendingPathComponent("paste-me.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "# Title menu fixture\n".write(to: file, atomically: true, encoding: .utf8)
        try "paste fixture\n".write(to: source, atomically: true, encoding: .utf8)
        let suite = "RepoDesk.TitleMenu.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let clipboard = NSPasteboard.general
        let savedClipboard = clipboard.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        let canUseClipboard = clipboard.setString("RepoDesk title menu probe", forType: .string)
            && clipboard.string(forType: .string) == "RepoDesk title menu probe"
        defer {
            clipboard.clearContents()
            let restored = savedClipboard.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            clipboard.writeObjects(restored)
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let state = AppState(
            workspace: WorkspaceSummary(url: root), selectedSection: .files,
            windowStateStore: UserDefaultsWindowStateStore(defaults: defaults),
            appPreferencesStore: UserDefaultsAppPreferencesStore(defaults: defaults), restoresWorkspaceOnLaunch: false
        )
        let host = NSHostingView(rootView: FilesView(appState: state))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0.01
        window.orderFront(nil)
        defer { window.close() }
        state.selectFile(file)
        try await settle(host)
        state.setMarkdownPreview(false)
        try await settle(host)

        let expected = ["复制", "粘贴", "重命名", "删除", "查看 Git 提交历史", "在Finder中打开",
                        "复制相对路径", "复制绝对路径", "复制名称"]
        let menu = try invokeTitleMenu(host, window: window)
        try require(titles(menu) == expected, "Source title menu differs from the single-file tree menu: \(titles(menu))")
        for (action, value) in [("复制相对路径", "docs/active.md"), ("复制绝对路径", file.path), ("复制名称", "active.md")] {
            _ = try invokeTitleMenu(host, window: window, action: action)
            if canUseClipboard {
                try require(clipboard.string(forType: .string) == value, "\(action) used the wrong file")
            }
        }

        // Right-click a tree item without opening it, then operate on the editor title.
        guard let treePresenter = descendants(host).first(where: {
            String(describing: type(of: $0)).contains("RightClickView") && $0.bounds.width > 220
                && $0.bounds.height < 32 && $0.convert($0.bounds, to: host).maxX < 445
        }) else { throw failure("Tree context menu presenter was not rendered") }
        _ = try invokeMenu(treePresenter, window: window, action: "复制名称")
        if canUseClipboard {
            try require(clipboard.string(forType: .string) != file.lastPathComponent,
                        "The independent tree selection fixture still targets the active file")
        }
        try await settle(host)
        _ = try invokeTitleMenu(host, window: window, action: "复制")
        if canUseClipboard {
            try require(FileSystemClipboard.fileURLs() == [file.standardizedFileURL], "Title copy followed the tree selection")
        }

        if canUseClipboard {
            FileSystemClipboard.copyItem(at: source)
            _ = try invokeTitleMenu(host, window: window, action: "粘贴")
            try await settle(host)
            try require(FileManager.default.fileExists(atPath: directory.appendingPathComponent("paste-me.txt").path),
                        "Title paste did not target the current file's parent directory")
        }

        state.setMarkdownPreview(true)
        try await settle(host)
        let previewMenu = try invokeTitleMenu(host, window: window, action: "复制相对路径")
        try require(titles(previewMenu) == expected, "Markdown preview lost the title menu")
        if canUseClipboard {
            try require(clipboard.string(forType: .string) == "docs/active.md", "Markdown preview lost the current path")
        }

        _ = try invokeTitleMenu(host, window: window, action: "删除")
        try await settle(host)
        try require(FileManager.default.fileExists(atPath: file.path), "Title delete bypassed confirmation")
        if !NSScreen.screens.isEmpty {
            try require(!window.sheets.isEmpty, "Title delete did not present confirmation")
            let sheetText = window.sheets.flatMap { accessibilityText($0) }.joined(separator: " ")
            try require(sheetText.contains("active.md") && !sheetText.contains("全部内容"),
                        "Title delete confirmation did not target the single displayed file: \(sheetText)")
            print("Title menu single-file delete confirmation passed")
        } else {
            print("Title menu delete sheet check skipped: macOS screen is unavailable")
        }
        print("Document file menu verification passed (source/Markdown, menu parity, action dispatch, file retained pending confirmation)")
        print(canUseClipboard ? "Title menu clipboard and paste destination checks passed"
              : "Title menu clipboard and paste destination checks skipped: macOS pasteboard service is unavailable")
    }

    private static func invokeTitleMenu(_ host: NSView, window: NSWindow, action: String? = nil) throws -> NSMenu {
        host.layoutSubtreeIfNeeded()
        guard let presenter = descendants(host).first(where: {
            String(describing: type(of: $0)).contains("RightClickView") && $0.bounds.width < 220
                && $0.convert($0.bounds, to: host).minX > 240
        }) else { throw failure("Document title context menu was not rendered") }
        return try invokeMenu(presenter, window: window, action: action)
    }

    private static func invokeMenu(_ presenter: NSView, window: NSWindow, action: String? = nil) throws -> NSMenu {
        let location = presenter.convert(NSPoint(x: presenter.bounds.midX, y: presenter.bounds.midY), to: nil)
        let event = NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        guard let menu = presenter.menu(for: event) else { throw failure("Right-click did not produce a menu") }
        menu.delegate?.menuWillOpen?(menu)
        defer { menu.delegate?.menuDidClose?(menu) }
        if let action {
            guard let item = menu.item(withTitle: action), let selector = item.action else {
                throw failure("Menu action is missing: \(action)")
            }
            try require(NSApp.sendAction(selector, to: item.target, from: item), "Menu action did not execute: \(action)")
        }
        return menu
    }

    private static func settle(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(350))
        host.layoutSubtreeIfNeeded()
    }
    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private static func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
    private static func accessibilityText(_ element: Any) -> [String] {
        guard let accessible = element as? NSAccessibilityProtocol else { return [] }
        return [accessible.accessibilityLabel()].compactMap { $0 }
            + (accessible.accessibilityChildren() ?? []).flatMap(accessibilityText)
    }
    private static func require(_ value: Bool, _ message: String) throws { if !value { throw failure(message) } }
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "DocumentFileMenu", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
