import Foundation
import PDFKit

/// Short lived, confined to the loading worker. Only a rendered bitmap may
/// cross back to the UI. No PDFKit object is shared with a view or cached.
package struct PDFTextSelection {
    private static let invalid = Problem("无法在 PDF 原页核实选区，原有摘录和批注已保留。")

    private let document: PDFDocument
    private let page: PDFPage
    package let range: NSRange
    package let lines: [CGRect]

    package func highlightedPage() throws -> CGImage {
        try Task.checkCancellation()
        return try withExtendedLifetime(document) {
            guard let ref = page.pageRef else { throw Self.invalid }
            return try OCRRecognizer.rasterize(ref, highlights: lines)
        }
    }

    package init(bytes: Data, digest: String, number: Int, offset: Int, quote: String) throws {
        try Task.checkCancellation()
        let original = try LibraryFormat.VerifiedOriginal(bytes, matching: digest)
        try self.init(original: original, number: number, offset: offset, quote: quote)
    }

    package init(original: LibraryFormat.VerifiedOriginal, number: Int, offset: Int, quote: String) throws {
        try Task.checkCancellation()
        guard (PDFPageLabel.first...Policy.maxPages).contains(number),
              offset >= 0, offset <= Policy.maxRecord, !quote.isEmpty,
              quote.utf8.count <= Policy.maxClippingCharacters * MemoryLayout<Unicode.Scalar>.size,
              quote.count <= Policy.maxClippingCharacters, quote == quote.clean,
              quote.rangeOfCharacter(from: LibraryFormat.badText) == nil else { throw Self.invalid }
        let document = try LibraryFormat.pdfDocument(original.bytes)
        let page = try LibraryFormat.pdfPage(document, at: number - PDFPageLabel.first, forRendering: true)
        guard let raw = page.string, raw.utf8.count <= Policy.maxRecord,
              let start = raw.firstIndex(where: { !$0.isWhitespace }),
              let last = raw.lastIndex(where: { !$0.isWhitespace }),
              raw[start...last].utf8.elementsEqual(raw.clean.utf8) else { throw Self.invalid }
        let length = raw[start...last].utf16.count
        guard offset <= length, quote.utf16.count <= length - offset else { throw Self.invalid }
        let span = NSRange(location: raw[..<start].utf16.count + offset, length: quote.utf16.count)
        guard NSMaxRange(span) <= page.numberOfCharacters,
              let exact = Range(span, in: raw), raw[exact].utf8.elementsEqual(quote.utf8),
              let selected = page.selection(for: span),
              selected.string?.utf8.elementsEqual(quote.utf8) == true else { throw Self.invalid }
        guard let ref = page.pageRef else { throw Self.invalid }
        let crop = ref.getBoxRect(.cropBox)
        let parts = selected.selectionsByLine()
        guard !parts.isEmpty, parts.count <= quote.utf16.count else { throw Self.invalid }
        var boxes = [CGRect]()
        for line in parts {
            try Task.checkCancellation()
            let rect = line.bounds(for: page)
            guard rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.width.isFinite, rect.height.isFinite, !rect.isEmpty,
                  line.pages.count == 1, line.pages.first === page else { throw Self.invalid }
            let visible = rect.intersection(crop)
            guard !visible.isNull, !visible.isEmpty else { throw Self.invalid }
            boxes.append(visible)
        }
        self.document = document
        self.page = page
        range = span
        lines = boxes
    }
}
