import AppKit
import SwiftUI

/// Records the native viewport rather than the selected row, which may be off screen.
@MainActor
struct WorkspaceTextSearchScrollPosition: NSViewRepresentable {
    let viewport: WorkspaceTextSearchViewport

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.connect = { [weak coordinator = context.coordinator] anchor in coordinator?.connect(anchor) }
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        context.coordinator.configure(viewport)
        context.coordinator.connect(view)
    }

    static func dismantleNSView(_ view: AnchorView, coordinator: Coordinator) {
        view.connect = nil
        coordinator.disconnect()
    }

    @MainActor
    final class AnchorView: NSView {
        var connect: ((AnchorView) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            connect?(self)
        }
        override func layout() {
            super.layout()
            connect?(self)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private weak var anchor: AnchorView?
        private weak var scroll: NSScrollView?
        private var viewport: WorkspaceTextSearchViewport?
        private var needsRestore = true
        private var retryScheduled = false
        private var restoreAttempts = 0

        func configure(_ viewport: WorkspaceTextSearchViewport) {
            guard self.viewport !== viewport else { return }
            self.viewport = viewport
            needsRestore = true
            restoreAttempts = 0
        }

        func connect(_ anchor: AnchorView) {
            self.anchor = anchor
            guard anchor.window != nil else { return }
            guard let enclosing = anchor.enclosingScrollView else {
                scheduleRetry()
                return
            }
            if scroll !== enclosing {
                NotificationCenter.default.removeObserver(self)
                scroll = enclosing
                needsRestore = true
                restoreAttempts = 0
                enclosing.identifier = NSUserInterfaceItemIdentifier("RepoDesk.FullTextSearch.Scroll")
                enclosing.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                    name: NSView.boundsDidChangeNotification, object: enclosing.contentView)
            }
            restoreIfNeeded()
        }

        private func restoreIfNeeded() {
            guard needsRestore, let scroll, scroll.window != nil, let viewport,
                  let document = scroll.documentView else { return }
            let height = scroll.contentView.bounds.height
            let maximum = max(0, document.frame.height - height)
            if (height <= 0 || document.frame.height <= 0 || maximum + 0.5 < viewport.offset), restoreAttempts < 12 {
                scheduleRetry()
                return
            }
            let offset = min(maximum, max(0, viewport.offset))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            needsRestore = false
            viewport.offset = offset
        }

        private func scheduleRetry() {
            guard !retryScheduled, restoreAttempts < 12 else { return }
            retryScheduled = true
            restoreAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self else { return }
                self.retryScheduled = false
                if let anchor = self.anchor { self.connect(anchor) }
            }
        }

        @objc private func scrolled() {
            guard !needsRestore, let scroll, scroll.window != nil, anchor?.window != nil else { return }
            viewport?.offset = max(0, scroll.contentView.bounds.minY)
        }

        func disconnect() {
            NotificationCenter.default.removeObserver(self)
            anchor = nil
            scroll = nil
        }
    }
}
