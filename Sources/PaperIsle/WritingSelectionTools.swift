import AppKit
import IsleCore

/// The permanent toolbar owns keyboard shortcuts. Its inline commands are
/// also available beside a short, single-line selection in the live editor.
struct WritingInlineCommand {
    let format: MarkdownFormat
    let symbol: String
    let label: String

    static let bold = Self(format: .bold, symbol: "bold", label: "加粗 ⌘B")
    static let italic = Self(format: .italic, symbol: "italic", label: "斜体 ⌘I")
    static let strike = Self(format: .strike, symbol: "strikethrough", label: "删除线")
    static let code = Self(format: .code, symbol: "chevron.left.forwardslash.chevron.right", label: "行内代码")
    static let all: [Self] = [.bold, .italic, .strike, .code]
}

enum WritingSelectionPolicy {
    static let settle: Duration = .milliseconds(140)
    static let padding: CGFloat = 3, rule: CGFloat = 1
    static let size = NSSize(width: ControlLayout.width * CGFloat(WritingInlineCommand.all.count) + padding * 2,
                             height: ControlLayout.height + padding * 2)

    static func allows(_ selection: WritingTextSelection, in plan: LiveMarkdown) -> Bool {
        let range = selection.range
        guard !selection.text.clean.isEmpty, (try? MarkdownPolicy.field(selection.text)) != nil,
              let line = plan.lines.first(where: { NSLocationInRange(range.location, $0.range) }),
              NSMaxRange(range) <= NSMaxRange(line.range), line.block != .fence, line.block != .code
        else { return false }
        return !plan.tables.contains { NSIntersectionRange($0.range, range).length > .zero }
    }

    /// Flipped text-view coordinates. Never cover a partly visible selection
    /// or clamp vertically into the selected line to make the bar fit.
    static func frame(for line: NSRect, in visible: NSRect) -> NSRect? {
        let area = visible.insetBy(dx: padding, dy: padding)
        guard !line.isEmpty, visible.contains(line), area.width >= size.width, area.height >= size.height else {
            return nil
        }
        let x = min(max(line.midX - size.width / 2, area.minX), area.maxX - size.width)
        for y in [line.minY - MarkdownLayout.gap - size.height, line.maxY + MarkdownLayout.gap] {
            let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            if area.contains(frame) { return frame }
        }
        return nil
    }
}

/// Scoped to one text view. No event monitor, key equivalents, new window or
/// changes to the SwiftUI selection. AppKit keeps the text as first responder.
@MainActor final class WritingSelectionTools: NSObject {
    private typealias Layout = WritingSelectionPolicy
    private weak var editor: MarkdownTextView?
    private var pending: Task<Void, Never>?
    private var selection: WritingTextSelection?
    private lazy var bar = makeBar()

    private func makeBar() -> NSVisualEffectView {
        let panel = NSVisualEffectView(frame: NSRect(origin: .zero, size: Layout.size))
        panel.material = .popover
        panel.blendingMode = .withinWindow
        panel.wantsLayer = true
        panel.layer?.cornerRadius = ControlLayout.radius
        panel.layer?.masksToBounds = true
        panel.layer?.borderWidth = Layout.rule
        for (index, item) in WritingInlineCommand.all.enumerated() {
            let button = NSButton(frame: NSRect(x: Layout.padding + CGFloat(index) * ControlLayout.width,
                                                y: Layout.padding, width: ControlLayout.width, height: ControlLayout.height))
            button.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: item.label)
            button.imagePosition = .imageOnly
            button.bezelStyle = .texturedRounded
            button.showsBorderOnlyWhileMouseInside = true
            button.refusesFirstResponder = true
            button.toolTip = item.label
            button.setAccessibilityLabel(item.label)
            button.tag = index
            button.target = self
            button.action = #selector(format(_:))
            panel.addSubview(button)
        }
        return panel
    }

    private static func active(_ view: MarkdownTextView) -> MarkdownSession? {
        guard view.isEditable, view.typography.live, !view.isHiddenOrHasHiddenAncestor,
              let window = view.window, window.isKeyWindow, window.firstResponder === view, window.attachedSheet == nil,
              let session = view.delegate as? MarkdownSession, session.view === view,
              !session.hasPendingInput, !session.finding, session.table == nil, session.writing == nil
        else { return nil }
        return session
    }

    func schedule(in view: MarkdownTextView, revision: UUID) {
        guard view.selectedRanges.count == 1 else { return }
        let range = view.selectedRange()
        guard range.length > .zero, range.length <= MarkdownPolicy.fieldBytes, Self.active(view) != nil,
              let scroll = view.enclosingScrollView, let window = view.window else { return }
        editor = view
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        let cancel = #selector(invalidated(_:))
        center.addObserver(self, selector: cancel, name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: cancel, name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: cancel, name: NSWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: cancel, name: NSWindow.willBeginSheetNotification, object: window)
        pending = Task { [weak self] in
            do { try await Task.sleep(for: Layout.settle) } catch { return }
            guard !Task.isCancelled, let self else { return }
            guard let view = self.editor, let session = Self.active(view),
                  let candidate = WritingTextSelection(in: view.string, range: range, revision: revision),
                  session.isCurrent(candidate), let plan = view.typography.plan,
                  Layout.allows(candidate, in: plan), let frame = self.frame(for: range, in: view),
                  let scroll = view.enclosingScrollView, !Task.isCancelled else { self.dismiss(); return }
            self.pending = nil
            self.selection = candidate
            self.bar.frame = scroll.convert(frame, from: view)
            scroll.addSubview(self.bar, positioned: .above, relativeTo: scroll.contentView)
            self.bar.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }

    private func frame(for range: NSRange, in view: MarkdownTextView) -> NSRect? {
        guard let manager = view.layoutManager, let container = view.textContainer else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.location != NSNotFound, glyphs.length > .zero else { return nil }
        var single = NSRange()
        let line = manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &single)
        guard NSIntersectionRange(single, glyphs) == glyphs else { return nil }
        let ink = manager.boundingRect(forGlyphRange: glyphs, in: container)
        let band = NSRect(x: ink.minX, y: line.minY, width: ink.width, height: line.height).union(ink)
        let origin = view.textContainerOrigin
        return Layout.frame(for: band.offsetBy(dx: origin.x, dy: origin.y), in: view.visibleRect)
    }

    @objc private func format(_ sender: NSButton) {
        guard let view = editor, let selection, let session = Self.active(view),
              session.isCurrent(selection), WritingInlineCommand.all.indices.contains(sender.tag)
        else { dismiss(); return }
        dismiss()
        session.format(WritingInlineCommand.all[sender.tag].format)
    }

    @objc private func invalidated(_ notification: Notification) { dismiss() }

    func dismiss() {
        guard editor != nil || pending != nil || selection != nil else { return }
        pending?.cancel()
        pending = nil
        NotificationCenter.default.removeObserver(self)
        if selection != nil { bar.removeFromSuperview() }
        selection = nil
        editor = nil
    }
}
