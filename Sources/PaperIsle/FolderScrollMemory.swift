import SwiftUI
import AppKit
import OSLog

/// One foreground folder page per workspace. Store only points and identities,
/// not the library, a view hierarchy or a durable reading-history record.
@MainActor final class FolderScrollMemory {
    static let limit = 128

    struct Key: Equatable {
        let scope: Scope
        let mode: FolderViewMode
        private let root: URL
        private let access: AccessMode

        init?(shelf: Shelf, scope: Scope, mode: FolderViewMode) {
            guard scope.libraryID == shelf.id, shelf.library.root.isFileURL else { return nil }
            self.scope = scope
            self.mode = mode
            root = shelf.library.root
            access = shelf.mode
        }
    }

    struct Range {
        let maximum: CGFloat

        init?(content: CGSize, visible: CGSize, minimumHeight: CGFloat = .zero) {
            // An intermediate frame with the preview alone may already scroll.
            // Do not clamp a saved offset until the document includes all grids.
            guard minimumHeight.isFinite, minimumHeight >= .zero, content.height >= minimumHeight else { return nil }
            guard content.width.isFinite, content.width > .zero, content.height.isFinite, content.height > .zero,
                  visible.width.isFinite, visible.width > .zero, visible.height.isFinite, visible.height > .zero
            else { return nil }
            maximum = max(.zero, content.height - visible.height)
        }
    }

    private var positions: [(key: Key, offset: CGFloat)] = []
    private weak var current: Visit?

    func enter(_ key: Key) -> Visit {
        let visit = Visit(memory: self, key: key)
        current = visit
        return visit
    }

    @MainActor final class Visit {
        let memory: FolderScrollMemory
        let key: Key
        var ready = false
        private(set) var pending = true

        fileprivate init(memory: FolderScrollMemory, key: Key) {
            self.memory = memory
            self.key = key
        }

        func restore(in range: Range) -> CGFloat? {
            guard memory.current === self, ready, pending else { return nil }
            let saved = memory.positions.first { $0.key == key }?.offset ?? .zero
            // A lazy grid may initially occupy just the clip, even after the
            // search has finished. Wait for its frame change, without polling.
            if saved > .zero && range.maximum == .zero { return nil }
            pending = false
            return min(saved, range.maximum)
        }

        func userDidScroll() { pending = false }

        func record(_ offset: CGFloat, in range: Range) {
            guard memory.current === self, ready, !pending, range.maximum > .zero, offset.isFinite else { return }
            let value = min(max(.zero, offset), range.maximum)
            if let index = memory.positions.firstIndex(where: { $0.key == key }) {
                if value > .zero, index == memory.positions.startIndex {
                    memory.positions[index].offset = value
                    return
                }
                memory.positions.remove(at: index)
            }
            guard value > .zero else { return }
            memory.positions.insert((key, value), at: memory.positions.startIndex)
            if memory.positions.count > FolderScrollMemory.limit { memory.positions.removeLast() }
        }
    }
}

/// A passive background of the whole grid, not a reusable row. Never resubmit
/// a saved position on tab changes or on repeated SwiftUI updates.
struct FolderScrollProbe: NSViewRepresentable {
    let memory: FolderScrollMemory
    private let key: FolderScrollMemory.Key?
    let ready: Bool
    let minimumHeight: CGFloat

    init(memory: FolderScrollMemory, shelf: Shelf, scope: Scope, mode: FolderViewMode, ready: Bool, minimumHeight: CGFloat) {
        self.memory = memory
        key = .init(shelf: shelf, scope: scope, mode: mode)
        self.ready = ready
        self.minimumHeight = minimumHeight
    }

    func makeNSView(context: Context) -> Host { Host(frame: .zero) }
    func updateNSView(_ view: Host, context: Context) {
        view.minimumHeight = minimumHeight
        view.update(memory: memory, key: key, ready: ready)
    }
    static func dismantleNSView(_ view: Host, coordinator: ()) { view.stop() }

    @MainActor final class Host: NSView {
        var minimumHeight: CGFloat = .zero
        private var visit: FolderScrollMemory.Visit?
        private weak var scroll: NSScrollView?
        private weak var document: NSView?
        private weak var scheduled: FolderScrollMemory.Visit?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(memory: FolderScrollMemory, key: FolderScrollMemory.Key?, ready: Bool) {
            guard let key else { stop(); return }
            if visit?.memory !== memory || visit?.key != key {
                visit = memory.enter(key)
            }
            visit?.ready = ready
            attach()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() } else { attach() }
        }

        override func layout() {
            super.layout()
            attach()
        }

        func stop() {
            visit = nil
            detach()
        }

        private func detach() {
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: scroll?.contentView)
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: document)
            center.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            scroll = nil
            document = nil
        }

        private func attach() {
            guard visit != nil, window != nil, let owner = enclosingScrollView, let body = owner.documentView else { return }
            if scroll !== owner || document !== body {
                detach()
                scroll = owner
                document = body
                let center = NotificationCenter.default
                owner.contentView.postsBoundsChangedNotifications = true
                body.postsFrameChangedNotifications = true
                center.addObserver(self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification,
                                   object: owner.contentView)
                center.addObserver(self, selector: #selector(schedule), name: NSView.frameDidChangeNotification, object: body)
                center.addObserver(self, selector: #selector(userScroll), name: NSScrollView.willStartLiveScrollNotification,
                                   object: owner)
            }
            schedule()
        }

        @objc private func userScroll() { visit?.userDidScroll() }

        @objc private func schedule() {
            guard let visit, visit.ready, visit.pending, scheduled !== visit else { return }
            scheduled = visit
            DispatchQueue.main.async { [weak self, weak visit] in
                guard let self, let visit, self.visit === visit else { return }
                self.scheduled = nil
                self.position(visit, restoring: true)
            }
        }

        @objc private func didScroll() {
            guard let visit else { return }
            if visit.pending { schedule() }
            else { position(visit, restoring: false) }
        }

        private func position(_ visit: FolderScrollMemory.Visit, restoring: Bool) {
            guard window != nil, let scroll, scroll === enclosingScrollView,
                  let document, document === scroll.documentView else { return }
            let clip = scroll.contentView
            var visible = document.convert(clip.bounds, from: clip)
            let bounds = document.bounds
            guard let range = FolderScrollMemory.Range(content: bounds.size, visible: visible.size,
                                                       minimumHeight: minimumHeight) else { return }
            let offset = document.isFlipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
            guard offset.isFinite else { return }
            if !restoring {
                visit.record(offset, in: range)
                return
            }
            guard let target = visit.restore(in: range), target != offset else { return }
            visible.origin.y = document.isFlipped ? bounds.minY + target : bounds.maxY - visible.height - target
            let point = clip.convert(visible, from: document).origin
            guard point.x.isFinite, point.y.isFinite else { return }
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
            Desktop.log.debug("Restored folder viewport")
        }
    }
}
