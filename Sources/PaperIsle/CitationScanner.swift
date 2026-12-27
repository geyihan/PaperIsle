import Foundation
import IsleCore

/// These labels are hints for a later review. A Markdown link never grants
/// access, identifies a particular attachment or supplies a historical revision.
struct NoteCitation: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        // The exporter can omit either filename or location. Do not infer
        // which one a single trailing label denotes from its spelling.
        case clipping(library: String, labels: [String])
        case topic(number: Int, document: Int, title: String, origin: String, locator: String)
    }

    let source: EntryKey
    let kind: Kind
    let attribution: String
    let headerRange: NSRange
    let quote: String
    let markdown: String
    let range: NSRange
    let newline: String
}

enum CitationScanner {
    private typealias Format = ClippingMarkdown.Format
    private typealias Topic = TopicReport.Format
    private enum Limits {
        static let clippingFields = 1...3
        static let topicFields = 4
        static let topicNumber = TopicPolicy.first...(TopicPolicy.maxDocuments * TopicPolicy.excerptsPerDocument)
        static let topicDocument = TopicPolicy.first...TopicPolicy.maxDocuments
        static let maxQuoteBytes = ClippingPolicy.maxQuote * MemoryLayout<Unicode.Scalar>.size
        static let maxLabel = max(ClippingPolicy.maxLibraryName, Policy.maxFileName, ClippingPolicy.maxLocator)
        static let maxHeaderBytes = TopicPolicy.maxPromptBytes
        static let lineEndings: Set<String> = [Format.newline, "\r\n", "\r"]
        static let tooMany = Problem("单篇笔记的引用数量超出核对上限。")
    }

    private struct Header {
        let source: EntryKey
        let kind: NoteCitation.Kind
        let attribution: String
        let newline: String
    }

    /// Only standalone attribution and quote paragraphs can pair. Work in
    /// UTF-16, like TextKit, without normalizing the surrounding document.
    static func scan(_ body: String) throws -> [NoteCitation] {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(body)
        guard body.contains(Format.documentLink) else { return [] }
        let text = body as NSString
        var result = [NoteCitation]()
        var fences = LiveMarkdown.Fences()
        var offset = Int.zero, start = Int.zero, stop = Int.zero
        var protected = false
        var headerRange = NSRange()
        var pending: Header?
        var firstBreak = ""

        func finishParagraph() throws {
            defer {
                start = offset
                stop = offset
                protected = false
                firstBreak = ""
            }
            let prior = pending
            pending = nil
            guard !protected, stop > start else { return }
            let range = NSRange(start..<stop)
            let block = text.substring(with: range)
            if let prior, let quote = try decodeQuote(block, header: prior) {
                guard result.count < ClippingPolicy.maxItems else { throw Limits.tooMany }
                result.append(NoteCitation(source: prior.source, kind: prior.kind, attribution: prior.attribution,
                                           headerRange: headerRange, quote: quote, markdown: block, range: range, newline: prior.newline))
            } else {
                headerRange = range
                pending = header(block, newline: firstBreak)
            }
        }

        while offset < text.length {
            try Task.checkCancellation()
            let rowStart = offset
            var contentEnd = offset
            text.getLineStart(nil, end: &offset, contentsEnd: &contentEnd,
                              for: NSRange(location: rowStart, length: .zero))
            guard offset > rowStart, contentEnd >= rowStart, contentEnd <= offset, offset <= text.length
            else { throw MarkdownPolicy.stale }
            let row = text.substring(with: NSRange(rowStart..<contentEnd))
            let line = row.drop(while: ChecklistSyntax.spaces.contains)
            if fences.consume(line, quoted: LiveMarkdown.quotedContent(in: line)) != nil { protected = true }
            if row.isEmpty {
                try finishParagraph()
            } else {
                if rowStart == start { firstBreak = text.substring(with: NSRange(contentEnd..<offset)) }
                stop = contentEnd
            }
        }
        try finishParagraph()
        return result
    }

    private static func header(_ value: String, newline: String) -> Header? {
        guard value.utf8.count <= Limits.maxHeaderBytes, Limits.lineEndings.contains(newline),
              !value.contains(where: \.isNewline), let item = ClippingMarkdown.sourceReference(in: value)
        else { return nil }
        let fields = item.label.components(separatedBy: Format.separator)
        let kind: NoteCitation.Kind
        if item.label.hasPrefix(TopicPolicy.markerStart) {
            guard fields.count == Limits.topicFields, let marker = fields.first,
                  let split = marker.firstIndex(of: Character(TopicPolicy.markerEnd)),
                  let number = Int(marker.dropFirst().prefix(while: { $0.isNumber })),
                  Limits.topicNumber.contains(number),
                  let document = Int(marker[split...].split(separator: Character(Topic.space)).last ?? ""),
                  Limits.topicDocument.contains(document),
                  marker == Topic.marker(number) + Topic.space + Topic.document(document),
                  let title = label(fields[1]), let origin = label(fields[2]), let locator = label(fields[3])
            else { return nil }
            kind = .topic(number: number, document: document, title: title, origin: origin, locator: locator)
        } else {
            guard Limits.clippingFields.contains(fields.count), let first = fields.first,
                  let library = label(first) else { return nil }
            let labels = fields.dropFirst().compactMap(label)
            guard labels.count == fields.count - 1 else { return nil }
            kind = .clipping(library: library, labels: labels)
        }
        return Header(source: item.key, kind: kind, attribution: value, newline: newline)
    }

    private static func label(_ field: String) -> String? {
        let restored = field.replacingOccurrences(of: ClippingMarkdown.encodedDot, with: ClippingMarkdown.middleDot)
        guard let decoded = ClippingMarkdown.decodedLiteral(restored),
              ClippingMarkdown.field(decoded).utf8.elementsEqual(field.utf8),
              !decoded.isEmpty, decoded.clean == decoded, decoded.count <= Limits.maxLabel,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return decoded
    }

    private static func decodeQuote(_ block: String, header: Header) throws -> String? {
        guard block.hasPrefix(Format.quote) else { return nil }
        let rows = block.components(separatedBy: header.newline)
        guard rows.count <= ClippingPolicy.maxQuote else { return nil }
        var lines = [String]()
        for (index, row) in rows.enumerated() {
            try Task.checkCancellation()
            guard row.hasPrefix(Format.quote) else { return nil }
            var escaped = row.dropFirst(Format.quote.count)
            if index < rows.count - 1 {
                guard escaped.hasSuffix(Format.hardBreak) else { return nil }
                escaped = escaped.dropLast(Format.hardBreak.count)
            }
            guard let plain = ClippingMarkdown.decodedLiteral(String(escaped)) else { return nil }
            lines.append(plain)
        }
        let quote = lines.joined(separator: Format.newline)
        guard !quote.clean.isEmpty else { return nil }
        switch header.kind {
        case .topic:
            guard rows.count == 1, quote.count <= Policy.excerptLength,
                  quote.utf8.count <= TopicPolicy.maxPromptBytes else { return nil }
        case .clipping:
            guard quote.count <= ClippingPolicy.maxQuote, quote.utf8.count <= Limits.maxQuoteBytes else { return nil }
        }
        return quote
    }
}
