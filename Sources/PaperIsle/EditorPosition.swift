import AppKit
import IsleCore
import OSLog

enum WritingMode: String, CaseIterable, Codable, Sendable {
    case live, source, split, preview

    var label: String {
        switch self {
        case .live: return "即时"
        case .source: return "源码"
        case .split: return "分栏"
        case .preview: return "预览"
        }
    }
}

/// The workspace verifies the exact source bytes separately. Never include
/// selected text, search terms, undo data or file references in a position.
struct EditorPosition: Codable, Equatable, Sendable {
    let mode: WritingMode
    let focused: Bool
    let showingOutline: Bool
    let wide: Bool
    private let location: Int
    private let length: Int
    let scrollY: CGFloat
    var selection: NSRange { NSRange(location: location, length: length) }

    // UTF-16 length never exceeds the UTF-8 byte limit. A loose height bound
    // rejects corrupt values before the actual clip size is known.
    private static let maximumY = CGFloat(Policy.maxRecord) * WritingLayout.pointSize

    init?(mode: WritingMode, focused: Bool, showingOutline: Bool, wide: Bool, selection: NSRange, scrollY: CGFloat) {
        guard mode != .preview || !focused,
              selection.location >= .zero, selection.location <= Policy.maxRecord,
              selection.length >= .zero, selection.length <= Policy.maxRecord - selection.location,
              scrollY.isFinite, scrollY >= .zero, scrollY <= Self.maximumY else { return nil }
        self.mode = mode
        self.focused = focused
        self.showingOutline = showingOutline
        self.wide = wide
        location = selection.location
        length = selection.length
        self.scrollY = scrollY
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let selection = NSRange(location: try values.decode(Int.self, forKey: .location),
                                length: try values.decode(Int.self, forKey: .length))
        guard let value = try Self(mode: values.decode(WritingMode.self, forKey: .mode),
                                   focused: values.decode(Bool.self, forKey: .focused),
                                   showingOutline: values.decode(Bool.self, forKey: .showingOutline),
                                   wide: values.decode(Bool.self, forKey: .wide), selection: selection,
                                   scrollY: values.decode(CGFloat.self, forKey: .scrollY)) else {
            throw DecodingError.dataCorruptedError(forKey: .location, in: values, debugDescription: "无效的写作位置")
        }
        self = value
    }

    @MainActor static func capture(_ session: EditorSession) -> Self? {
        guard let markdown = session.markdown, let view = markdown.view, !markdown.hasPendingInput,
              view.string.utf8.elementsEqual(session.input.body.utf8),
              view.selectedRanges.count == 1,
              (try? MarkdownPolicy.check(view.selectedRange(), in: session.input.body)) != nil else { return nil }
        // When TextKit changes the document height, AppKit can move the view's
        // frame above the clip origin. Use document coordinates even for hidden tabs.
        let scroll = view.enclosingScrollView
        let offset = (scroll as? MarkdownScrollView)?.pending?.scrollY ?? scroll.map {
            let clip = $0.contentView
            return view.convert(clip.bounds, from: clip).minY - view.bounds.minY
        } ?? .zero
        return Self(mode: markdown.mode, focused: markdown.focused, showingOutline: markdown.showingOutline,
                    wide: markdown.wide, selection: view.selectedRange(), scrollY: max(.zero, offset))
    }
}

/// The first frame may be empty. Long live documents additionally wait for
/// the asynchronous layout pass. A user's selection or scroll always wins.
@MainActor final class MarkdownScrollView: NSScrollView {
    private(set) var pending: EditorPosition?
    private var scheduled = false

    func prepare(_ position: EditorPosition, in view: MarkdownTextView) {
        guard !view.hasMarkedText(), !view.updatingMark,
              (try? MarkdownPolicy.check(position.selection, in: view.string)) != nil else { return }
        view.setSelectedRange(position.selection)
        if position.scrollY > .zero, position.mode != .preview { pending = position }
    }

    func cancelRestore() { pending = nil }

    override func scrollWheel(with event: NSEvent) {
        cancelRestore()
        super.scrollWheel(with: event)
    }

    override func layout() {
        super.layout()
        scheduleRestore()
    }

    func scheduleRestore() {
        guard pending != nil, !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.restoreViewport()
        }
    }

    private func restoreViewport() {
        guard let position = pending, let view = documentView as? MarkdownTextView,
              let container = view.textContainer, let manager = view.layoutManager,
              contentView.bounds.width > .zero, contentView.bounds.height > .zero,
              position.mode != .live || view.typography.plan != nil else { return }
        pending = nil
        guard !view.hasMarkedText(), !view.updatingMark, view.selectedRange() == position.selection,
              (view.delegate as? MarkdownSession)?.mode == position.mode else { return }
        manager.ensureLayout(for: container)
        // Compute both the available height and the new origin after layout.
        // The new frame may have a different (or negative) origin after restart.
        var visible = view.convert(contentView.bounds, from: contentView)
        let limit = max(.zero, view.bounds.height - visible.height)
        visible.origin.y = view.bounds.minY + min(position.scrollY, limit)
        contentView.scroll(to: contentView.convert(visible, from: view).origin)
        reflectScrolledClipView(contentView)
        MarkdownLayout.log.debug("Restored Markdown viewport")
    }
}
