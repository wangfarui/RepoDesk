import Foundation

/// A small content-keyed cache: unsaved buffers and disk changes cannot reuse
/// spans from an older document. All mutable state is protected by the lock.
final class JavaNavigationSyntaxCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: [JavaSyntaxHighlightSpan]] = [:]
    private var order: [String] = []
    private var costs: [String: Int] = [:]
    private var bytes = 0

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            order.removeAll()
            costs.removeAll()
            bytes = 0
        }
    }

    func highlights(in text: String) -> [JavaSyntaxHighlightSpan] {
        if let cached = lock.withLock({ entries[text] }) { return cached }
        let spans = JavaSyntaxHighlighter.highlights(in: text)
        // The highlighter supports cancellation and may have returned partial
        // work. Never let a cancelled request poison a subsequent navigation.
        guard !Task.isCancelled, text.utf8.count <= 1_000_000 else { return spans }
        lock.withLock {
            guard entries[text] == nil else { return }
            let cost = text.utf8.count + spans.count * 64
            guard cost <= 8 * 1_024 * 1_024 else { return }
            while order.count >= 16 || bytes + cost > 8 * 1_024 * 1_024 {
                let removed = order.removeFirst()
                entries.removeValue(forKey: removed)
                bytes -= costs.removeValue(forKey: removed) ?? 0
            }
            entries[text] = spans
            costs[text] = cost
            bytes += cost
            order.append(text)
        }
        return spans
    }
}
