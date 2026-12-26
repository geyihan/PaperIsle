import AppKit

/// Fences retain their source lines and remain hit-testable in TextKit.
/// An inactive line reserves just enough room for the inset or language.
struct LiveCodeBlock: Sendable {
    struct Spacer: Sendable {
        enum Kind { case edge, header, blank }
        let range: NSRange
        let kind: Kind

        func folded(for selection: NSRange) -> Bool {
            if selection.length > .zero {
                return kind == .blank || NSIntersectionRange(range, selection).length == .zero
            }
            return !NSLocationInRange(selection.location, range)
        }

        @MainActor func collapse(in storage: NSTextStorage) {
            let style = NSMutableParagraphStyle()
            let height = kind == .header ? CodeSurface.header : kind == .edge ? CodeSurface.inset : CodeSurface.blank
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            style.lineBreakMode = .byClipping
            // Don't null out line breaks. This preserves caret stops, CRLF
            // boundaries and the last line of a file without a final newline.
            storage.addAttribute(.paragraphStyle, value: style, range: range)
            if kind != .blank { storage.addAttribute(.foregroundColor, value: NSColor.clear, range: range) }
        }
    }

    let opening: NSRange
    let closing: NSRange
    let language: String?
    let tokens: [CodeSyntax.Token]
    var range: NSRange { NSRange(opening.location..<NSMaxRange(closing)) }

    @MainActor func draw(in view: MarkdownTextView, visible: NSRange, folded: Set<Int>) {
        guard NSIntersectionRange(range, visible).length > .zero, let rect = bounds(in: view) else { return }
        let header = folded.contains(opening.location)
        let label = header ? (language ?? MarkdownCodeAction.plain) + " ▾" : nil
        CodeSurface.draw(rect, label: label, palette: view.theme.palette)
        if header && rect.width > MarkdownCodeAction.copyWidth * 2 {
            let at = NSPoint(x: rect.maxX - MarkdownCodeAction.copyWidth + CodeSurface.inset,
                             y: rect.minY + CodeSurface.inset)
            (MarkdownCodeAction.copy as NSString).draw(at: at, withAttributes: [
                .font: NSFont.systemFont(ofSize: CodeSurface.labelSize),
                .foregroundColor: view.theme.palette?.secondary ?? NSColor.secondaryLabelColor])
        }
    }

    @MainActor func bounds(in view: MarkdownTextView) -> NSRect? {
        guard let manager = view.layoutManager, let container = view.textContainer,
              NSMaxRange(range) <= manager.textStorage?.length ?? .zero else { return nil }
        let first = manager.glyphIndexForCharacter(at: opening.location)
        let last = manager.glyphIndexForCharacter(at: NSMaxRange(closing) - 1)
        let top = manager.lineFragmentRect(forGlyphAt: first, effectiveRange: nil).minY
        let bottom = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).maxY
        let origin = view.textContainerOrigin
        return NSRect(x: origin.x, y: origin.y + top, width: container.size.width, height: bottom - top)
    }
}

enum CodeSurface {
    static let inset: CGFloat = 10, blank: CGFloat = 8, header: CGFloat = 26
    static let horizontal: CGFloat = 15, spacing: CGFloat = 3, labelSize: CGFloat = 11
    static let tint: CGFloat = 0.08, border: CGFloat = 0.16, stroke: CGFloat = 0.75

    static func background(_ palette: DocumentPalette?) -> NSColor {
        palette?.codeBackground ?? NSColor.systemGray.withAlphaComponent(tint)
    }

    static func draw(_ rect: NSRect, label: String?, palette: DocumentPalette?) {
        guard rect.width > .zero, rect.height > .zero else { return }
        let outline = NSBezierPath(roundedRect: rect, xRadius: DocumentMetrics.radius, yRadius: DocumentMetrics.radius)
        background(palette).setFill()
        outline.fill()
        let secondary = palette?.secondary ?? .secondaryLabelColor
        secondary.withAlphaComponent(border).setStroke()
        outline.lineWidth = stroke
        outline.stroke()
        if let label, rect.width > horizontal * 2 {
            let area = NSRect(x: rect.minX + horizontal, y: rect.minY + inset, width: rect.width - horizontal * 2,
                              height: min(header - inset, rect.height))
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let font = NSFont.monospacedSystemFont(ofSize: labelSize, weight: .medium)
            (label as NSString).draw(in: area, withAttributes: [.font: font, .foregroundColor: secondary,
                                                                 .paragraphStyle: paragraph])
        }
    }
}
