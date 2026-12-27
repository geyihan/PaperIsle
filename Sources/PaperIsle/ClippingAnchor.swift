import Foundation
import IsleCore

/// TextKit offsets refer to the displayed UTF-16 text, never the underlying Markdown bytes.
enum ClippingAnchor {
    static func capture(entry: Entry, page: ReadingPage, selection: NSRange) throws -> Clipping {
        guard let content = Content(entry, page) else { throw Problem("文档已变化，请重新选择文字。") }
        guard let range = content.indices(selection),
              let start = page.text[range].firstIndex(where: { !$0.isWhitespace }),
              let last = page.text[range].lastIndex(where: { !$0.isWhitespace }) else {
            throw Problem("请先在正文或原文中选择文字。")
        }
        let trimmed = start..<page.text.index(after: last)
        let span = NSRange(trimmed, in: page.text)
        guard content.permits(span), span.location <= ClippingPolicy.maxOffset else {
            throw Problem("请在正文或原文中选择连续文字，避开文件名、页码和操作按钮。")
        }
        let source = entry.doc.sources.first { $0.id == page.sourceID }
        let heading = page.outline.last { $0.id <= span.location }?.label
        let locator = page.location(at: span.location) ?? heading
        var item = Clipping(id: UUID(), key: entry.id, sourceID: page.sourceID,
                            documentTitle: entry.doc.title, libraryName: entry.libraryName,
                            sourceName: source?.name, locator: locator.flatMap(label),
                            quote: String(page.text[trimmed]), note: "", offset: span.location,
                            created: Date(), modified: entry.doc.modified)
        if source?.attachmentKind == .pdf {
            let map = try PDFReadingMap(entry: entry, page: page)
            item.pdfAnchor = try map.capture(span, quote: item.quote, locator: item.locator)
        }
        try item.validate()
        return item
    }

    static func locate(_ item: Clipping, entry: Entry, page: ReadingPage) -> NSRange? {
        locateAll([item], entry: entry, page: page).first
    }

    static func locateAll(_ items: [Clipping], entry: Entry, page: ReadingPage) -> [NSRange] {
        guard !items.isEmpty, items.count <= ClippingPolicy.maxItems,
              let content = Content(entry, page) else { return [] }
        var results = [NSRange]()
        let legacyPDF = entry.doc.sources.first { $0.id == page.sourceID }?.attachmentKind == .pdf
        let pdf = items.contains(where: { $0.pdfAnchor != nil }) ? try? PDFReadingMap(entry: entry, page: page) : nil
        // Byte keys preserve the exact representation of composed/decomposed characters.
        var searched = [Data: NSRange]()
        let missing = NSRange(location: NSNotFound, length: 0)
        for item in items {
            if Task.isCancelled { return [] }
            guard item.key == page.entryKey, item.sourceID == page.sourceID,
                  (try? item.validate()) != nil, item.quote == item.quote.clean else { continue }
            if let anchor = item.pdfAnchor {
                // Never move an anchored quotation to a different page or
                // to another occurrence after the original has changed.
                if let pdf, let match = try? pdf.locate(anchor, quote: item.quote, locator: item.locator) {
                    results.append(match)
                }
                continue
            }
            let old = NSRange(location: item.offset, length: item.quote.utf16.count)
            // A legacy PDF offset includes generated page labels. Equal timestamps
            // cannot prove which copy of a repeated phrase was selected.
            if !legacyPDF, item.modified == page.entryModified, content.permits(old),
               content.text.compare(item.quote, options: .literal, range: old) == .orderedSame,
               content.indices(old) != nil {
                results.append(old)
                continue
            }
            let key = Data(item.quote.utf8)
            let match = searched[key] ?? content.uniqueMatch(item.quote) ?? missing
            searched[key] = match
            if match != missing { results.append(match) }
        }
        return results
    }

    static func label(_ value: String) -> String? {
        let limit = ClippingPolicy.maxLocator
        let plain = value.components(separatedBy: .controlCharacters).joined(separator: " ").clean
        var result = ""
        for character in plain.prefix(limit) {
            guard result.utf8.count + character.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size else { break }
            result.append(character)
        }
        return result.clean.isEmpty ? nil : result.clean
    }

    /// Contiguous spans allow cross-paragraph selection but never include generated controls or PDF page labels.
    enum Match: Equatable {
        case absent, unique(NSRange), ambiguous
    }

    struct Content {
        let page: ReadingPage
        let text: NSString
        private var spans = [NSRange]()

        init?(_ entry: Entry, _ page: ReadingPage) {
            guard entry.id == page.entryKey, entry.doc.modified == page.entryModified else { return nil }
            if let id = page.sourceID, !entry.doc.sources.contains(where: { $0.id == id }) { return nil }
            self.page = page
            text = page.text as NSString
            var first: Int?
            for (index, run) in page.runs.enumerated() {
                // The generated heading before the list of files shares the typography of user headings.
                let next = index + 1
                let generated = run.style == .heading && page.runs.indices.contains(next)
                    && page.runs[next].style == .reference
                if !generated && (run.style == .body || run.style == .heading || run.style == .code || run.style == .quote) {
                    if first == nil { first = run.range.location }
                } else if let start = first {
                    spans.append(NSRange(location: start, length: run.range.location - start))
                    first = nil
                }
            }
            if let start = first { spans.append(NSRange(location: start, length: text.length - start)) }
        }

        func permits(_ range: NSRange) -> Bool {
            spans.contains { $0.location <= range.location && NSMaxRange(range) <= NSMaxRange($0) }
        }

        // Page metadata, dates, action labels and adjacent PDF pages must
        // never become context for a historical quote.
        func surroundings(_ selection: NSRange) -> (before: String, after: String)? {
            guard let range = indices(selection),
                  let span = spans.first(where: {
                      $0.location <= selection.location && NSMaxRange(selection) <= NSMaxRange($0)
                  }), let bounds = indices(span) else { return nil }
            let before = page.text[bounds.lowerBound..<range.lowerBound].suffix(LocationPolicy.context)
            let after = page.text[range.upperBound..<bounds.upperBound].prefix(LocationPolicy.context)
            return (String(before), String(after))
        }

        func indices(_ range: NSRange) -> Range<String.Index>? {
            guard range.location >= 0, range.location <= text.length, range.length > 0,
                  range.length <= text.length - range.location else { return nil }
            let utf16 = page.text.utf16
            let lower = utf16.index(utf16.startIndex, offsetBy: range.location)
            let upper = utf16.index(lower, offsetBy: range.length)
            guard let start = lower.samePosition(in: page.text),
                  let end = upper.samePosition(in: page.text) else { return nil }
            return start..<end
        }

        func uniqueMatch(_ quote: String) -> NSRange? {
            guard case .unique(let range) = matches(quote) else { return nil }
            return range
        }

        func matches(_ quote: String) -> Match {
            guard !quote.isEmpty else { return .absent }
            var match: NSRange?
            for span in spans {
                var start = span.location
                let end = NSMaxRange(span)
                while start < end {
                    if Task.isCancelled { return .absent }
                    let scope = NSRange(location: start, length: end - start)
                    let found = text.range(of: quote, options: .literal, range: scope)
                    if found.location == NSNotFound { break }
                    if indices(found) != nil {
                        guard match == nil else { return .ambiguous }
                        match = found
                    }
                    // Advance by one unit so overlapping repeats such as "aa" in "aaa" are ambiguous.
                    start = found.location + 1
                }
            }
            return match.map(Match.unique) ?? .absent
        }
    }
}
