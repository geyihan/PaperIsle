import CoreText
import Foundation
import IsleCore

/// A4 in points. Printer fitting operates on these same vector pages.
private enum Paper {
    static let size = CGRect(x: 0, y: 0, width: 595, height: 842)
    static let margin: CGFloat = 44, gap: CGFloat = 10, pad: CGFloat = 5
    static let width = size.width - margin * 2, height = size.height - margin * 2
    static let title: CGFloat = 22, text: CGFloat = 12, cell: CGFloat = 10
    static let headings: [CGFloat] = [18, 16, 15, 14, 13, 12]
    static let leading: CGFloat = 1.6, border: CGFloat = 0.5
    static let shade = CGColor(gray: 0.96, alpha: 1), edge = CGColor(gray: 0.80, alpha: 1)
    static let mark = CGColor(red: 1, green: 0.93, blue: 0.56, alpha: 1)
    static let strike = CGColor(gray: 0.12, alpha: 1)
    static let decoration = NSAttributedString.Key("PaperIsleWritingDecoration")
    static let highlightKey = "highlight", strikeKey = "strike"
    static let highlightDescent: CGFloat = 0.24, strikePosition: CGFloat = 0.31
    static let normal = "Helvetica", strong = "Helvetica-Bold", mono = "Menlo", italic = "Helvetica-Oblique"
}

/// Lines, not whole code blocks or table rows, are the pagination unit.
/// Data is drawn on a private context, without WebKit or printing the editor UI.
final class WritingPDF {
    private let context: CGContext
    private let buffer: NSMutableData
    private var cursor = Paper.size.height - Paper.margin
    private var pages = Int.zero

    private init() throws {
        let data = NSMutableData()
        var box = Paper.size
        guard let sink = CGDataConsumer(data: data),
              let pdf = CGContext(consumer: sink, mediaBox: &box, nil) else { throw WritingOutputPolicy.failed }
        buffer = data
        context = pdf
    }

    static func render(_ article: WritingOutput) throws -> Data {
        let writer = try WritingPDF()
        try writer.startPage()
        do {
            try writer.paragraph(article.title, size: Paper.title, face: Paper.strong)
            for block in article.blocks {
                try Task.checkCancellation()
                try writer.draw(block, article: article)
            }
        } catch {
            writer.finish()
            throw error
        }
        writer.finish()
        guard writer.buffer.length <= Policy.maxBatchBytes else { throw WritingOutputPolicy.limit }
        return writer.buffer as Data
    }

    private func finish() {
        context.endPDFPage()
        context.closePDF()
    }

    private func startPage() throws {
        guard pages < Policy.maxPages, buffer.length <= Policy.maxBatchBytes else { throw WritingOutputPolicy.limit }
        if pages > .zero { context.endPDFPage() }
        context.beginPDFPage(nil)
        pages += 1
        cursor = Paper.size.height - Paper.margin
    }

    private func draw(_ block: MarkdownPreviewBlock, article: WritingOutput) throws {
        if let table = block.table {
            try grid(table)
            return
        }
        guard let p = block.paragraph else { return }
        if let path = WritingOutput.picture(block), let image = article.images[path] {
            let desired = NoteImage.displayWidth(in: p.text).map(CGFloat.init) ?? CGFloat(image.width)
            let scale = min(min(Paper.width, desired) / CGFloat(image.width), Paper.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
            if cursor - height < Paper.margin { try startPage() }
            cursor -= height
            context.draw(image, in: CGRect(x: (Paper.size.width - width) / 2, y: cursor, width: width, height: height))
            cursor -= Paper.gap
        } else if p.role == .heading {
            let level = max(.zero, min(p.level, Paper.headings.count) - 1)
            try paragraph(p.text, size: Paper.headings[level], face: Paper.strong)
        } else if p.role == .code {
            try paragraph(p.text, size: Paper.cell, face: Paper.mono, shaded: true)
        } else if LiveMarkdown.isRule(p.text[...]) {
            if cursor - Paper.gap < Paper.margin { try startPage() }
            context.setFillColor(Paper.edge)
            context.fill(CGRect(x: Paper.margin, y: cursor, width: Paper.width, height: Paper.border))
            cursor -= Paper.gap
        } else {
            try paragraph(p.blockQuote?.text ?? p.text, size: Paper.text, face: Paper.normal, shaded: p.blockQuote != nil)
        }
    }

    private func lines(_ text: String, width: CGFloat, size: CGFloat, face: String) throws -> [CTLine] {
        let source = NSMutableAttributedString(string: "")
        func append(_ value: String, style: LiveMarkdown.Style?) {
            let name: String
            switch style {
            case .bold: name = Paper.strong
            case .italic, .formula: name = Paper.italic
            case .code: name = Paper.mono
            default: name = face
            }
            let font = CTFontCreateWithName(name as CFString, size, nil)
            var attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font]
            if style == .highlight { attributes[Paper.decoration] = Paper.highlightKey }
            if style == .strike { attributes[Paper.decoration] = Paper.strikeKey }
            source.append(NSAttributedString(string: value, attributes: attributes))
        }
        if face == Paper.mono { append(text, style: nil) }
        else { HTMLText.runs(text, append: append) }
        let typesetter = CTTypesetterCreateWithAttributedString(source)
        var result = [CTLine]()
        var offset = Int.zero
        while offset < source.length {
            let count = CTTypesetterSuggestLineBreak(typesetter, offset, width)
            guard count > .zero, count <= source.length - offset else { throw WritingOutputPolicy.failed }
            result.append(CTTypesetterCreateLine(typesetter, CFRange(location: offset, length: count)))
            offset += count
        }
        return result
    }

    private func drawLine(_ line: CTLine, x: CGFloat, top: CGFloat, size: CGFloat,
                          width: CGFloat, alignment: MarkdownTable.Alignment = .natural) {
        let used = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let space = max(.zero, width - used)
        let inset = alignment == .right ? space : alignment == .center ? space / 2 : 0
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.textMatrix = .identity
        context.translateBy(x: x + inset, y: top - size)
        if used > width { context.scaleBy(x: width / used, y: 1) }
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] where CTRunGetGlyphCount(run) > .zero {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let style = attributes[Paper.decoration.rawValue] as? String else { continue }
            var start = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: .zero, length: 1), &start)
            let length = CGFloat(CTRunGetTypographicBounds(run, CFRange(), nil, nil, nil))
            let highlight = style == Paper.highlightKey
            context.setFillColor(highlight ? Paper.mark : Paper.strike)
            let origin = size * (highlight ? -Paper.highlightDescent : Paper.strikePosition)
            context.fill(CGRect(x: start.x, y: origin, width: length,
                                height: highlight ? size * (1 + Paper.highlightDescent) : Paper.border))
        }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func paragraph(_ text: String, size: CGFloat, face: String, shaded: Bool = false) throws {
        let pad = shaded ? Paper.pad : .zero
        let width = Paper.width - pad * 2
        let height = size * Paper.leading
        for line in try lines(text, width: width, size: size, face: face) {
            if cursor - height < Paper.margin { try startPage() }
            if shaded {
                context.setFillColor(Paper.shade)
                context.fill(CGRect(x: Paper.margin, y: cursor - height, width: Paper.width, height: height))
            }
            drawLine(line, x: Paper.margin + pad, top: cursor, size: size, width: width)
            cursor -= height
        }
        cursor -= Paper.gap
    }

    private func grid(_ table: MarkdownTable) throws {
        guard !table.alignments.isEmpty else { throw WritingOutputPolicy.failed }
        let column = Paper.width / CGFloat(table.alignments.count)
        let width = column - Paper.pad * 2, height = Paper.cell * Paper.leading
        for (index, row) in table.rows.enumerated() {
            try Task.checkCancellation()
            guard row.count == table.alignments.count else { throw WritingOutputPolicy.failed }
            let header = index == .zero
            let columns = try row.map { try lines($0, width: width, size: Paper.cell, face: header ? Paper.strong : Paper.normal) }
            let count = max(1, columns.map(\.count).max() ?? .zero)
            let full = height * CGFloat(count) + Paper.pad * 2
            if full <= Paper.height && cursor - full < Paper.margin { try startPage() }
            var offset = Int.zero
            while offset < count {
                if cursor - height - Paper.pad * 2 < Paper.margin { try startPage() }
                let room = Int((cursor - Paper.margin - Paper.pad * 2) / height)
                let end = min(count, offset + room)
                guard end > offset else { throw WritingOutputPolicy.failed }
                let used = CGFloat(end - offset) * height + Paper.pad * 2
                for (number, lines) in columns.enumerated() {
                    let x = Paper.margin + CGFloat(number) * column
                    let rect = CGRect(x: x, y: cursor - used, width: column, height: used)
                    if header {
                        context.setFillColor(Paper.shade)
                        context.fill(rect)
                    }
                    context.setStrokeColor(Paper.edge)
                    context.stroke(rect, width: Paper.border)
                    for line in offset..<end where line < lines.count {
                        drawLine(lines[line], x: x + Paper.pad, top: cursor - Paper.pad - CGFloat(line - offset) * height,
                                 size: Paper.cell, width: width, alignment: table.alignments[number])
                    }
                }
                cursor -= used
                offset = end
            }
        }
        cursor -= Paper.gap
    }
}
