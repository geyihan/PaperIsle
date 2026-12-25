import AppKit
import SwiftUI
import IsleCore

enum GridMetrics {
    static let line: CGFloat = 1, rowHeight: CGFloat = 33, headingHeight: CGFloat = 36
    static let horizontal: CGFloat = 10, vertical: CGFloat = 7, pointSize: CGFloat = 14
    static let previewWidth: CGFloat = 112, fill: CGFloat = 0.09, rule: CGFloat = 0.38
    static let delimiter = 1
}

/// A table retains the exact positions of its source lines. Drawing and clicks
/// use the same TextKit fragments, including after wrapping the preceding prose.
struct MarkdownGrid {
    struct Hit: Equatable {
        let range: NSRange
        let cell: MarkdownCell
    }

    private typealias Metrics = GridMetrics
    let table: MarkdownTable
    let offset: Int

    init(_ table: MarkdownTable, offset: Int = .zero) {
        self.table = table
        self.offset = offset
    }

    var range: NSRange { absolute(table.range) }

    private func absolute(_ local: NSRange) -> NSRange {
        NSRange(location: local.location + offset, length: local.length)
    }

    func intersects(_ selection: NSRange) -> Bool {
        if selection.length > .zero { return NSIntersectionRange(selection, range).length > .zero }
        return selection.location > range.location && selection.location < NSMaxRange(range)
    }

    // A field lives in the text view, so it scrolls with its source line.
    // Recompute from TextKit whenever reflow moves the grid.
    @MainActor func rect(for cell: MarkdownCell, in view: NSTextView) -> NSRect? {
        guard table.rows.indices.contains(cell.row), table.alignments.indices.contains(cell.column) else { return nil }
        let index = cell.row == .zero ? cell.row : cell.row + Metrics.delimiter
        guard table.lineRanges.indices.contains(index), let manager = view.layoutManager,
              let container = view.textContainer, let storage = view.textStorage,
              NSMaxRange(range) <= storage.length else { return nil }
        let row = absolute(table.lineRanges[index])
        guard row.location < storage.length else { return nil }
        let glyph = manager.glyphIndexForCharacter(at: row.location)
        let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let origin = view.textContainerOrigin
        let padding = container.lineFragmentPadding
        let width = (container.size.width - padding * 2) / CGFloat(table.alignments.count)
        guard width.isFinite, width > .zero else { return nil }
        return NSRect(x: origin.x + padding + CGFloat(cell.column) * width, y: origin.y + fragment.minY,
                      width: width, height: fragment.height)
    }

    /// Keep a real line for the delimiter to preserve search and selection.
    /// Its one-point height becomes the rule immediately beneath the header.
    @MainActor func arrange(in text: NSMutableAttributedString, size: CGFloat = Metrics.pointSize) {
        guard NSMaxRange(range) <= text.length else { return }
        // Some theme fonts extend below the line fragment. Keep their glyphs
        // invisible until the table returns to normal text for selection.
        text.addAttribute(.foregroundColor, value: NSColor.clear, range: range)
        for (index, line) in table.lineRanges.enumerated() {
            let style = NSMutableParagraphStyle()
            let height = index == Metrics.delimiter ? Metrics.line :
                max(index == .zero ? Metrics.headingHeight : Metrics.rowHeight, size + Metrics.vertical * 2)
            style.minimumLineHeight = height
            style.maximumLineHeight = height
            style.lineBreakMode = .byClipping
            let region = text.mutableString.lineRange(for: absolute(line))
            text.addAttribute(.paragraphStyle, value: style, range: region)
            if index == Metrics.delimiter {
                text.addAttribute(.font, value: NSFont.systemFont(ofSize: Metrics.line), range: region)
            }
        }
    }

    @MainActor static func draw(_ grids: [Self], in view: NSTextView, dirty: NSRect, theme: DocumentTheme,
                                size: CGFloat = Metrics.pointSize, hit: NSPoint? = nil) -> Hit? {
        guard !grids.isEmpty, let manager = view.layoutManager, let container = view.textContainer,
              let storage = view.textStorage, container.size.width.isFinite else { return nil }
        let origin = view.textContainerOrigin
        let local = dirty.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: local, in: container)
        let visible = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let padding = container.lineFragmentPadding
        let width = container.size.width - padding * 2
        guard width > .zero else { return nil }
        let palette = theme.palette
        let ink = GridInk(palette: palette, size: size)
        for grid in grids {
            if grid.range.location >= NSMaxRange(visible) { break }
            guard NSMaxRange(grid.range) <= storage.length, NSIntersectionRange(visible, grid.range).length > .zero,
                  !grid.table.alignments.isEmpty else { continue }
            for (index, line) in grid.table.lineRanges.enumerated() {
                let absolute = grid.absolute(line)
                guard NSIntersectionRange(absolute, visible).length > .zero else { continue }
                let glyph = manager.glyphIndexForCharacter(at: absolute.location)
                let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let band = NSRect(x: origin.x + padding, y: origin.y + fragment.minY, width: width, height: fragment.height)
                guard dirty.intersects(band) else { continue }
                if index == Metrics.delimiter {
                    if hit == nil { ink.divider(band) }
                    continue
                }
                let row = index > Metrics.delimiter ? index - Metrics.delimiter : index
                let values = grid.table.rows[row]
                let step = width / CGFloat(values.count)
                if let point = hit {
                    guard band.contains(point) else { continue }
                    let column = Int((point.x - band.minX) / step)
                    if values.indices.contains(column) {
                        return Hit(range: grid.range, cell: MarkdownCell(row: row, column: column))
                    }
                    continue
                }
                ink.background(band, header: row == .zero)
                for column in values.indices {
                    let cell = NSRect(x: band.minX + CGFloat(column) * step, y: band.minY, width: step, height: band.height)
                    ink.draw(values[column], alignment: grid.table.alignments[column], header: row == .zero,
                             lastColumn: column == values.indices.last, rect: cell)
                }
            }
        }
        return nil
    }
}

@MainActor private struct GridInk {
    private typealias Metrics = GridMetrics
    let base, ink, accent, border: NSColor
    let font, header: NSFont

    init(palette: DocumentPalette?, size: CGFloat) {
        base = palette?.canvas ?? .textBackgroundColor
        ink = palette?.body ?? .labelColor
        accent = palette?.accent ?? .controlAccentColor
        border = (palette?.secondary ?? .systemGray).withAlphaComponent(Metrics.rule)
        font = palette?.font(size: size, strong: false, serif: false) ?? .systemFont(ofSize: size)
        header = palette?.font(size: size, strong: true, serif: false) ?? .systemFont(ofSize: size, weight: .semibold)
    }

    func divider(_ rect: NSRect) {
        base.setFill()
        rect.fill()
        border.setFill()
        rect.fill()
    }

    func background(_ band: NSRect, header: Bool) {
        base.setFill()
        band.fill()
        if header {
            accent.withAlphaComponent(Metrics.fill).setFill()
            band.fill()
        }
    }

    func draw(_ value: String, alignment: MarkdownTable.Alignment, header isTitle: Bool, lastColumn: Bool, rect: NSRect) {
        let paragraph = NSMutableParagraphStyle()
        switch alignment {
        case .natural: paragraph.alignment = .natural
        case .left: paragraph.alignment = .left
        case .right: paragraph.alignment = .right
        case .center: paragraph.alignment = .center
        }
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: value, attributes: [
            .paragraphStyle: paragraph, .font: isTitle ? header : font, .foregroundColor: ink
        ])
        let height = ceil(text.size().height)
        let box = rect.insetBy(dx: Metrics.horizontal, dy: max(.zero, (rect.height - height) / 2))
        if box.width > .zero { text.draw(in: box) }
        // Neighbouring cells share one rule. The delimiter owns the rule
        // between the column headers and the first data row.
        border.setFill()
        rect.divided(atDistance: Metrics.line, from: .minXEdge).slice.fill()
        if lastColumn { rect.divided(atDistance: Metrics.line, from: .maxXEdge).slice.fill() }
        rect.divided(atDistance: Metrics.line, from: isTitle ? .minYEdge : .maxYEdge).slice.fill()
    }
}

struct MarkdownGridPreview: View {
    let table: MarkdownTable
    let palette: DocumentPalette?
    private typealias Metrics = GridMetrics

    var body: some View {
        ScrollView(.horizontal) {
            Grid(horizontalSpacing: .zero, verticalSpacing: .zero) {
                ForEach(table.rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(table.alignments.indices, id: \.self) { column in
                            let alignment = table.alignments[column].alignment
                            Text(verbatim: table.rows[row][column])
                                .font(.system(size: Metrics.pointSize, weight: row == .zero ? .semibold : .regular))
                                .multilineTextAlignment(alignment)
                                .foregroundStyle(Color(nsColor: palette?.body ?? .labelColor))
                                .padding(.horizontal, Metrics.horizontal).padding(.vertical, Metrics.vertical)
                                .frame(minWidth: Metrics.previewWidth, maxWidth: Metrics.previewWidth * 2,
                                       minHeight: Metrics.rowHeight, maxHeight: .infinity,
                                       alignment: alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
                                .background(row == .zero ? Color(nsColor: palette?.accent ?? .controlAccentColor).opacity(Metrics.fill) : .clear)
                                .border(Color(nsColor: palette?.secondary ?? .systemGray).opacity(Metrics.rule), width: Metrics.line)
                        }
                    }
                }
            }
        }
    }
}

extension MarkdownGrid {
    /// Lay out only unambiguous rendered rows. Inline Markdown can change
    /// character offsets, so source offsets must never index the reading page.
    static func reading(_ source: String, display: AttributedString, offset: Int) -> [Self]? {
        guard source.contains(MarkdownTablePolicy.pipe), let originals = try? MarkdownTable.parse(source), !originals.isEmpty else { return nil }
        let text = String(display.characters)
        if text.utf8.elementsEqual(source.utf8) { return originals.map { Self($0, offset: offset) } }
        // The reader may already have unescaped a literal pipe. In that case
        // splitting the displayed row again would invent an extra column.
        if MarkdownTable.decode(source[...]).utf8.elementsEqual(text.utf8) {
            let body = source as NSString
            var prior = Int.zero, position = Int.zero
            return originals.compactMap { table in
                var lines = [NSRange]()
                for line in table.lineRanges {
                    let gap = body.substring(with: NSRange(prior..<line.location))
                    position += MarkdownTable.decode(gap[...]).utf16.count
                    let raw = body.substring(with: line)
                    let width = MarkdownTable.decode(raw[...]).utf16.count
                    lines.append(NSRange(location: position, length: width))
                    position += width
                    prior = NSMaxRange(line)
                }
                guard let first = lines.first else { return nil }
                let range = NSRange(first.location..<position)
                return Self(MarkdownTable(range: range, lineRanges: lines, rows: table.rows,
                                          alignments: table.alignments), offset: offset)
            }
        }
        guard let tables = try? MarkdownTable.parse(text), originals.count == tables.count else { return nil }
        return zip(originals, tables).compactMap { original, table in
            guard original.rows.count == table.rows.count, original.alignments == table.alignments else { return nil }
            return Self(table, offset: offset)
        }
    }
}

struct MarkdownPreviewBlock: Identifiable {
    let id: Int
    let table: MarkdownTable?
    let paragraph: Paragraph?

    static func parse(_ source: String, forOutput: Bool = false) -> [Self] {
        var result = [Self]()
        let body = source as NSString
        var cursor = Int.zero
        func prose(until end: Int) {
            guard end > cursor else { return }
            let text = body.substring(with: NSRange(location: cursor, length: end - cursor))
            for paragraph in Paragraph.parse(text) {
                // Imported notes can have adjacent image lines with no blank
                // separator. Split only this preview, never the reader's text
                // (which carries search and clipping anchors) or a code block.
                guard paragraph.role == .body, paragraph.text.contains(ReadingPolicy.separator) else {
                    result.append(Self(id: result.count, table: nil, paragraph: paragraph))
                    continue
                }
                let lines = WikiLinks.lines(in: paragraph.text)
                var start = lines.startIndex
                func append(_ range: Range<Int>) {
                    guard !range.isEmpty else { return }
                    let part = lines[range].joined(separator: ReadingPolicy.separator)
                    result.append(Self(id: result.count, table: nil,
                                       paragraph: Paragraph(id: result.count, text: part, role: .body)))
                }
                for index in lines.indices where NoteImage.destination(lines[index]) != nil
                    || LiveMarkdown.isRule(lines[index].drop(while: WikiLinks.indentation.contains)) {
                    append(start..<index)
                    start = lines.index(after: index)
                    append(index..<start)
                }
                append(start..<lines.endIndex)
            }
        }
        for table in (try? MarkdownTable.parse(source, forOutput: forOutput)) ?? [] {
            prose(until: table.range.location)
            result.append(Self(id: result.count, table: table, paragraph: nil))
            cursor = NSMaxRange(table.range)
        }
        prose(until: body.length)
        return result
    }
}
