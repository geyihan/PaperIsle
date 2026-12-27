import Foundation
import IsleCore

/// Parent clippings carry the document and source IDs and the unmodified
/// quotation. Offsets are relative to the trimmed native text of one PDF page.
struct PDFTextAnchor: Codable, Equatable, Sendable {
    let digest: String
    let number: Int
    let offset: Int

    static let invalid = Problem("PDF 原件、页码或选区无效，无法核对原页。")

    func validate(quote: String, locator: String?) throws {
        guard LibraryFormat.validDigest(digest), let locator, PDFPageLabel.number(locator) == number,
              quote.utf8.count <= ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size,
              !quote.isEmpty, quote.count <= ClippingPolicy.maxQuote, quote == quote.clean,
              offset >= 0, offset <= Policy.maxRecord, quote.utf16.count <= Policy.maxRecord - offset
        else { throw Self.invalid }
    }
}

/// Construct once per displayed PDF. Page labels, headings and inter-page
/// whitespace are deliberately outside the selectable text for this map.
struct PDFReadingMap {
    private let digest: String
    private let spans: [Int: NSRange]
    private let content: ClippingAnchor.Content

    init(entry: Entry, page: ReadingPage) throws {
        guard let content = ClippingAnchor.Content(entry, page), let id = page.sourceID,
              entry.doc.sources.count <= Policy.maxFiles,
              Set(entry.doc.sources.map(\.id)).count == entry.doc.sources.count,
              let file = entry.doc.sources.first(where: { $0.id == id }),
              (try? LibraryFormat.validateOriginal(name: file.name, digest: file.digest)) != nil,
              file.attachmentKind == .pdf, !file.segments.isEmpty,
              file.segments.count <= Policy.maxPages else { throw PDFTextAnchor.invalid }
        var ranges = [Int: NSRange]()
        var previous = 0
        var remaining = Policy.maxRecord
        for run in page.runs {
            try Task.checkCancellation()
            guard let index = run.segmentIndex else { continue }
            guard run.style == .body, index == ranges.count, file.segments.indices.contains(index)
            else { throw PDFTextAnchor.invalid }
            let segment = file.segments[index]
            guard let number = PDFPageLabel.number(segment.locator), number > previous,
                  !segment.text.isEmpty, segment.text.utf8.count <= remaining,
                  run.range.length == segment.text.utf16.count,
                  content.text.substring(with: run.range).utf8.elementsEqual(segment.text.utf8)
            else { throw PDFTextAnchor.invalid }
            remaining -= segment.text.utf8.count
            previous = number
            ranges[number] = run.range
        }
        guard ranges.count == file.segments.count else { throw PDFTextAnchor.invalid }
        self.content = content
        digest = file.digest
        spans = ranges
    }

    func capture(_ range: NSRange, quote: String, locator: String?) throws -> PDFTextAnchor {
        guard let locator, let number = PDFPageLabel.number(locator), let span = spans[number],
              range.location >= span.location, range.location < NSMaxRange(span) else {
            throw PDFTextAnchor.invalid
        }
        let anchor = PDFTextAnchor(digest: digest, number: number, offset: range.location - span.location)
        guard try locate(anchor, quote: quote, locator: locator) == range else { throw PDFTextAnchor.invalid }
        return anchor
    }

    func locate(_ anchor: PDFTextAnchor, quote: String, locator: String?) throws -> NSRange {
        try anchor.validate(quote: quote, locator: locator)
        guard anchor.digest == digest, let span = spans[anchor.number],
              anchor.offset <= span.length, quote.utf16.count <= span.length - anchor.offset
        else { throw PDFTextAnchor.invalid }
        let found = NSRange(location: span.location + anchor.offset, length: quote.utf16.count)
        guard content.indices(found) != nil, content.text.substring(with: found).utf8.elementsEqual(quote.utf8)
        else { throw PDFTextAnchor.invalid }
        return found
    }
}
