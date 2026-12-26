import AppKit
import IsleCore

private enum WikiLayout {
    static let width: CGFloat = 318, minimumWidth: CGFloat = 156
    static let inset: CGFloat = 6, header: CGFloat = 24, row: CGFloat = 28
    static let preview: CGFloat = 94, previewLines = 3
    static let hover: Duration = .milliseconds(350)
    static let highlight: CGFloat = 0.24
    static let previous = -1, next = 1
}

/// A child of this editor's scroll view. No window, global key monitor or
/// text-storage attributes are needed for completion or hover previews.
@MainActor final class MarkdownWikiOverlay: NSObject {
    private typealias Layout = WikiLayout
    private typealias Rule = MarkdownWikiPolicy
    private weak var editor: MarkdownTextView?
    private var panel: NSVisualEffectView?
    private var query: MarkdownWikiQuery?
    private var items = [MarkdownWiki.Item]()
    private var selected = Int.zero
    private var pending: Task<Void, Never>?
    private var completing = false
    private var identity: MarkdownWiki.Identity?

    private func active(_ view: MarkdownTextView, typing: Bool) -> MarkdownSession? {
        guard view.isEditable, !view.isHiddenOrHasHiddenAncestor, let window = view.window,
              window.isKeyWindow, window.attachedSheet == nil, !typing || window.firstResponder === view,
              let session = view.delegate as? MarkdownSession, session.view === view, !session.hasPendingInput,
              !session.finding, session.writing == nil, session.table == nil, view.selectedRanges.count == 1
        else { return nil }
        return session
    }

    func changed(in view: MarkdownTextView) {
        dismiss()
        guard view.string.contains(Rule.opening), !view.updatingMark, !view.hasMarkedText(),
              view.undoManager?.isUndoing != true, view.undoManager?.isRedoing != true else { return }
        // AppKit may notify the delegate before it has advanced the caret.
        completing = true
        pending = Task { [weak self, weak view] in
            guard !Task.isCancelled, let self, let view else { return }
            defer { if !Task.isCancelled { self.completing = false; self.pending = nil } }
            guard let session = self.active(view, typing: true),
                  let request = MarkdownWikiQuery(in: view.string, selection: view.selectedRange()),
                  let source = session.wikiSource() else { return }
            let worker = Task.detached(priority: .userInitiated) { source.search(request.text) }
            let options = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, self.active(view, typing: true) === session,
                  view.selectedRange() == request.selection, session.wikiSource()?.identity == source.identity,
                  let window = view.window else { return }
            let screen = view.firstRect(forCharacterRange: request.selection, actualRange: nil)
            let caret = view.convert(window.convertFromScreen(screen), from: nil)
            self.show(source, results: options, request: request, at: caret, in: view)
        }
    }

    func selectionChanged(in view: MarkdownTextView) {
        if panel != nil, query?.selection != view.selectedRange() { dismiss() }
    }

    func validate(in session: MarkdownSession) {
        if let identity, session.wikiSource()?.identity != identity { dismiss() }
    }

    private func present(_ view: MarkdownTextView, source: MarkdownWiki, anchor: NSRect,
                         height: CGFloat) -> NSVisualEffectView? {
        let area = view.visibleRect.insetBy(dx: Layout.inset, dy: Layout.inset)
        let width = min(area.width, Layout.width)
        guard let scroll = view.enclosingScrollView, let window = view.window,
              area.intersects(anchor.insetBy(dx: -Layout.inset, dy: .zero)), width >= Layout.minimumWidth else { return nil }
        let x = min(max(anchor.minX, area.minX), area.maxX - width)
        let below = anchor.maxY + Layout.inset
        let y = below + height <= area.maxY ? below : anchor.minY - Layout.inset - height
        let frame = NSRect(x: x, y: y, width: width, height: height)
        guard area.contains(frame) else { return nil }
        let box = NSVisualEffectView(frame: scroll.convert(frame, from: view))
        box.material = .popover
        box.blendingMode = .withinWindow
        box.wantsLayer = true
        box.layer?.cornerRadius = ControlLayout.radius
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = MistLayout.separator
        scroll.addSubview(box, positioned: .above, relativeTo: scroll.contentView)
        box.layer?.borderColor = NSColor.separatorColor.cgColor
        panel = box
        editor = view
        identity = source.identity
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        let cancel = #selector(invalidated(_:))
        center.addObserver(self, selector: cancel, name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: cancel, name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: cancel, name: NSWindow.willBeginSheetNotification, object: window)
        return box
    }

    private func show(_ source: MarkdownWiki, results: [MarkdownWiki.Item], request: MarkdownWikiQuery,
                      at anchor: NSRect, in view: MarkdownTextView) {
        let area = view.visibleRect.insetBy(dx: Layout.inset, dy: Layout.inset)
        let available = max(area.maxY - anchor.maxY, anchor.minY - area.minY) - Layout.inset
        guard available.isFinite, available >= Layout.header + Layout.row + Layout.inset else { return }
        let rows = min(CGFloat(Rule.maximum), (available - Layout.header - Layout.inset) / Layout.row)
        let options = results.prefix(Int(rows))
        let height = Layout.header + Layout.inset + CGFloat(options.count) * Layout.row
        guard let box = present(view, source: source, anchor: anchor, height: height) else { return }
        query = request
        items = Array(options)
        let heading = NSTextField(labelWithString: items.isEmpty ? Rule.noResults : Rule.instructions)
        heading.frame = NSRect(x: Layout.inset, y: height - Layout.header,
                               width: box.bounds.width - Layout.inset * 2, height: Layout.header - Layout.inset)
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        heading.textColor = .secondaryLabelColor
        heading.lineBreakMode = .byTruncatingTail
        box.addSubview(heading)
        for (index, item) in items.enumerated() {
            let caption = item.context.isEmpty ? item.title : item.title + "  ·  " + item.context
            let button = NSButton(title: caption, target: self, action: #selector(insert(_:)))
            button.frame = NSRect(x: Layout.inset, y: Layout.inset + CGFloat(items.count - index - 1) * Layout.row,
                                  width: box.bounds.width - Layout.inset * 2, height: Layout.row)
            button.tag = index
            button.isBordered = false
            button.refusesFirstResponder = true
            button.alignment = .left
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.wantsLayer = true
            button.layer?.cornerRadius = ControlLayout.radius
            button.toolTip = caption
            box.addSubview(button)
        }
        highlight()
    }

    private func highlight() {
        guard let panel else { return }
        for case let button as NSButton in panel.subviews {
            let color = button.tag == selected ? NSColor.selectedContentBackgroundColor.withAlphaComponent(Layout.highlight) : .clear
            button.layer?.backgroundColor = color.cgColor
        }
    }

    @objc private func insert(_ sender: NSButton) {
        guard sender.superview === panel else { return }
        accept(sender.tag)
    }

    private func accept(_ index: Int) {
        guard let view = editor, let session = active(view, typing: true), let source = session.wikiSource(),
              let query, items.indices.contains(index) else { dismiss(); return }
        let item = items[index]
        dismiss()
        session.insertWiki(item, request: query, in: source)
    }

    func handle(_ command: Selector, in view: MarkdownTextView) -> Bool {
        guard editor === view, query != nil, active(view, typing: true) != nil else { return false }
        if command == #selector(NSResponder.cancelOperation(_:)) { dismiss(); return true }
        guard !items.isEmpty else { dismiss(); return false }
        if command == #selector(NSResponder.moveDown(_:)) || command == #selector(NSResponder.moveUp(_:)) {
            let delta = command == #selector(NSResponder.moveDown(_:)) ? Layout.next : Layout.previous
            selected = (selected + items.count + delta) % items.count
            highlight()
            return true
        }
        if command == #selector(NSResponder.insertNewline(_:)) || command == #selector(NSResponder.insertTab(_:)) {
            accept(selected)
            return true
        }
        return false
    }

    func hover(_ point: NSPoint, in view: MarkdownTextView) {
        guard query == nil, !completing else { return }
        dismiss()
        guard view.selectedRange().length == .zero, view.string.contains(Rule.opening) else { return }
        pending = Task { [weak self, weak view] in
            do { try await Task.sleep(for: Layout.hover) } catch { return }
            guard !Task.isCancelled, let self, let view, let session = self.active(view, typing: false),
                  let manager = view.layoutManager, let container = view.textContainer else { return }
            let origin = view.textContainerOrigin
            let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
            let index = manager.characterIndex(for: local, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
            guard let label = MarkdownWikiQuery.label(in: view.string, at: index),
                  let source = session.wikiSource(), let target = source.preview(label: label) else { return }
            let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
            guard rect.contains(point),
                  let box = self.present(view, source: source, anchor: rect, height: Layout.preview) else { return }
            let content = target.body.clean
            let excerpt = content.isEmpty ? Rule.noBody : String(content.prefix(Rule.excerptLength))
            let title = NSTextField(labelWithString: target.title)
            title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            title.lineBreakMode = .byTruncatingTail
            let text = NSTextField(wrappingLabelWithString: excerpt)
            text.maximumNumberOfLines = Layout.previewLines
            text.lineBreakMode = .byWordWrapping
            text.textColor = .secondaryLabelColor
            let area = box.bounds.insetBy(dx: Layout.inset, dy: Layout.inset)
            title.frame = NSRect(x: area.minX, y: area.maxY - Layout.header, width: area.width, height: Layout.header)
            text.frame = NSRect(x: area.minX, y: area.minY, width: area.width, height: area.height - Layout.header)
            box.addSubview(title)
            box.addSubview(text)
        }
    }

    func endHover() {
        if query == nil, !completing { dismiss() }
    }

    @objc private func invalidated(_ notification: Notification) { dismiss() }

    func dismiss() {
        pending?.cancel()
        pending = nil
        completing = false
        if panel != nil { NotificationCenter.default.removeObserver(self) }
        panel?.removeFromSuperview()
        panel = nil
        editor = nil
        identity = nil
        query = nil
        items.removeAll()
        selected = .zero
    }
}
