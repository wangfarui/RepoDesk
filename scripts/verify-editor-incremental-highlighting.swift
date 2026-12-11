import AppKit
import SwiftUI
@testable import RepoDesk

@MainActor private final class HighlightText { var value: String; init(_ value: String) { self.value = value } }
private struct HighlightFailure: Error, CustomStringConvertible { let description: String }

@main @MainActor enum VerifyIncrementalHighlighting {
    static func main() async throws {
        _ = NSApplication.shared
        let text = HighlightText("class Example {\n    private String value = \"中文 😀\";\n    void run() { helper(); }\n    void helper() {}\n}\n")
        let host = NSHostingView(rootView: NativeCodeEditor(
            text: Binding(get: { text.value }, set: { text.value = $0 }), isEditable: true,
            style: .source(fileExtension: "java"), contentIdentity: "incremental.java", fontSize: 13,
            usesAsyncSourceStyling: true))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        guard let view = findTextView(host) else { throw HighlightFailure(description: "Missing source editor") }
        try await verifyColors(view, scenario: "initial source")
        for (find, replacement) in [
            ("value", "newValue"), ("private", "/* private"), ("void helper", "*/ void helper"),
            ("/* ", ""), ("*/ ", ""), ("中文 😀", "😀 中文测试"),
            ("String", "java.util.List<String>"), ("class Example", "// 🧪\nclass Example"),
            ("helper();", "helper();\n        helper();")
        ] {
            let range = (view.string as NSString).range(of: find)
            guard range.location != NSNotFound else { throw HighlightFailure(description: "Missing edit target: \(find)") }
            view.insertText(replacement, replacementRange: range)
            try await verifyColors(view, scenario: "replace \(find)")
        }
        let samePrefix = view.string + "\n"
        view.insertText(samePrefix, replacementRange: NSRange(location: 0, length: (view.string as NSString).length))
        try await verifyColors(view, scenario: "replace complete buffer with unchanged prefix")
        view.insertText(view.string, replacementRange: NSRange(location: 0, length: (view.string as NSString).length))
        try await verifyColors(view, scenario: "replace complete buffer with identical text")
        for _ in 0..<3 {
            view.undoManager?.undo()
            try await verifyColors(view, scenario: "undo")
        }
        for _ in 0..<3 {
            view.undoManager?.redo()
            try await verifyColors(view, scenario: "redo")
        }
        print("Incremental source highlighting passed (multiline comments, UTF-16 edits, inserted lines, undo/redo)")
    }

    private static func verifyColors(_ view: NSTextView, scenario: String) async throws {
        let expected = NSTextView(frame: .zero)
        NativeTextStorageUpdater.update(view.string, style: .source(fileExtension: "java"),
            fontSize: 13, styleChanged: true, mode: .replace, in: expected)
        let start = ContinuousClock.now
        while !matches(view.textStorage!, expected.textStorage!) {
            guard start.duration(to: .now) < .seconds(3) else {
                throw HighlightFailure(description: "Incremental attributes differ from a fresh render after \(scenario): \(difference(view.textStorage!, expected.textStorage!))")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func difference(_ actual: NSTextStorage, _ expected: NSTextStorage) -> String {
        guard actual.length == expected.length else { return "length \(actual.length) != \(expected.length)" }
        for index in 0..<actual.length {
            for key in [NSAttributedString.Key.foregroundColor, .font] {
                let a = actual.attribute(key, at: index, effectiveRange: nil) as? NSObject
                let b = expected.attribute(key, at: index, effectiveRange: nil) as? NSObject
                if key == .font, equalFont(a as? NSFont, b as? NSFont) { continue }
                if a != b { return "offset=\(index) key=\(key.rawValue) actual=\(String(describing: a)) expected=\(String(describing: b))" }
            }
        }
        return "none"
    }

    private static func equalFont(_ a: NSFont?, _ b: NSFont?) -> Bool {
        guard let a, let b else { return a == b }
        return a.pointSize == b.pointSize && a.fontDescriptor.symbolicTraits.contains(.italic)
            == b.fontDescriptor.symbolicTraits.contains(.italic)
    }

    private static func matches(_ actual: NSTextStorage, _ expected: NSTextStorage) -> Bool {
        guard actual.length == expected.length else { return false }
        for index in 0..<actual.length {
            let aColor = actual.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
            let bColor = expected.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
            let aFont = actual.attribute(.font, at: index, effectiveRange: nil) as? NSFont
            let bFont = expected.attribute(.font, at: index, effectiveRange: nil) as? NSFont
            // AppKit substitutes fallback font families while laying out CJK/emoji,
            // including adjacent spaces. Font size and italic traits must be stable.
            if aColor != bColor || !equalFont(aFont, bFont) { return false }
        }
        return true
    }

    private static func findTextView(_ view: NSView) -> NSTextView? {
        if let text = view as? NSTextView { return text }
        return view.subviews.lazy.compactMap { findTextView($0) }.first
    }
}
