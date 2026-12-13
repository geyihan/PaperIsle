import AppKit

/// Paint behind the glyphs. Neither block padding nor rules add characters to
/// the page, so saved clipping anchors still address the same UTF-16 offsets.
struct ReadingDecorations {
    private typealias Metrics = DocumentMetrics
    private enum Kind {
        case heading(DocumentDecoration), code, quote
    }
    private struct Block {
        let kind: Kind
        let rect: NSRect
    }
    private let palette: DocumentPalette
    private var blocks = [Block]()

    @MainActor
    init?(page: ReadingPage, palette: DocumentPalette?, view: NSTextView) {
        guard let palette, let manager = view.layoutManager, let storage = manager.textStorage,
              let container = view.textContainer, container.size.width > .zero else { return nil }
        self.palette = palette
        let origin = view.textContainerOrigin
        for run in page.runs where run.range.length > .zero && NSMaxRange(run.range) <= storage.length {
            let kind: Kind
            switch run.style {
            case .quote: kind = .quote
            case .code: kind = .code
            case .title, .heading:
                let decoration = palette.decoration(run.depth ?? Metrics.firstHeading)
                guard decoration != .none else { continue }
                kind = .heading(decoration)
            default: continue
            }
            let start = manager.glyphIndexForCharacter(at: run.range.location)
            let end = manager.glyphIndexForCharacter(at: NSMaxRange(run.range) - 1)
            guard start <= end, end < manager.numberOfGlyphs else { continue }
            let top = manager.lineFragmentUsedRect(forGlyphAt: start, effectiveRange: nil).minY
            let bottom = manager.lineFragmentUsedRect(forGlyphAt: end, effectiveRange: nil).maxY
            guard bottom > top else { continue }
            let rect = NSRect(x: origin.x, y: origin.y + top, width: container.size.width, height: bottom - top)
            blocks.append(Block(kind: kind, rect: rect))
        }
    }

    func draw(in dirty: NSRect) {
        for block in blocks {
            let rect = block.rect
            if rect.minY - Metrics.gap > dirty.maxY { break }
            guard rect.maxY + Metrics.gap + Metrics.shortHeight >= dirty.minY else { continue }
            let padded = rect.insetBy(dx: .zero, dy: -Metrics.gap)
            switch block.kind {
            case .code:
                palette.codeBackground.setFill()
                rounded(padded).fill()
            case .quote:
                palette.quoteBackground.setFill()
                padded.fill()
                if let color = palette.quoteRule { stripe(padded, color: color) }
            case .heading(.stripe): stripe(rect, color: palette.rule)
            case .heading(.banner): gradient(padded)
            case .heading(.shortRule):
                let width = min(rect.width, Metrics.shortWidth)
                gradient(NSRect(x: rect.midX - width / 2, y: rect.maxY + Metrics.gap,
                                width: width, height: Metrics.shortHeight))
            case .heading(.underline):
                palette.rule.setFill()
                NSRect(x: rect.minX, y: floor(rect.maxY + Metrics.gap), width: rect.width, height: Metrics.rule).fill()
            case .heading(.none): break
            }
        }
    }

    private func rounded(_ rect: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: Metrics.radius, yRadius: Metrics.radius)
    }

    private func gradient(_ rect: NSRect) {
        let path = rounded(rect)
        if let fill = NSGradient(colors: palette.gradient) {
            fill.draw(in: path, angle: .zero)
        } else {
            palette.rule.setFill()
            path.fill()
        }
    }

    private func stripe(_ rect: NSRect, color: NSColor) {
        color.setFill()
        NSRect(x: rect.minX, y: rect.minY, width: Metrics.stripe, height: rect.height).fill()
    }
}
