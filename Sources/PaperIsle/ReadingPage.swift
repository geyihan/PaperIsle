import Foundation
import IsleCore

enum ReadingAction { case find, next, previous, outline, start, searchResult }
enum ReadingLink: Equatable {
    case document(EntryKey)
    case original(UUID)
    case preview(UUID)
    case excerpt(UUID, String)
    case edit
    case summary
}

/// A list result points into the original document, never into its formatted preview.
struct ReadingSearchTarget: Equatable {
    let term: String
    let sourceID: UUID?
    let segmentIndex: Int?

    init?(_ hit: SearchHit?, in entry: Entry) {
        guard let hit, hit.recognizedPage == nil else { return nil }
        let term = ReadingPolicy.query(hit.term)
        guard !term.isEmpty else { return nil }
        if let id = hit.sourceID {
            guard let source = entry.doc.sources.first(where: { $0.id == id }),
                  let index = hit.segmentIndex, source.segments.indices.contains(index) else {
                ReadingPolicy.log.warning("Ignored stale source search result")
                return nil
            }
        } else if hit.segmentIndex != nil {
            ReadingPolicy.log.warning("Ignored segment index without a source")
            return nil
        }
        self.term = term
        sourceID = hit.sourceID
        segmentIndex = hit.segmentIndex
    }
}

struct ReadingPage {
    // Inline Markdown, entities, wiki links and table delimiters all require
    // ASCII punctuation. Leave line breaks and control characters to Foundation.
    private static let richTextMarkers = CharacterSet.punctuationCharacters.union(.symbols)
        .intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7F}"))
        .union(.controlCharacters).union(.newlines)

    enum Style { case info, title, heading, body, code, reference, excerpt, locator, action, citation, quote }
    struct Run {
        let style: Style
        let depth: Int?
        let range: NSRange
        let formatted: AttributedString?
        let link: ReadingLink?
        let segmentIndex: Int?
        let language: String?
        let continuesCode: Bool
    }
    struct DocumentLink {
        let headingDepth: Int?
        let range: NSRange
        let key: EntryKey
    }
    struct Section: Identifiable {
        let id: Int
        let label: String
        let depth: Int
    }

    let id = UUID()
    let entryKey: EntryKey
    let entryModified: Date
    let sourceID: UUID?
    private(set) var text = ""
    private(set) var runs = [Run]()
    private(set) var documentLinks = [DocumentLink]()
    private(set) var grids = [MarkdownGrid]()
    private(set) var referenceCounts: [String: Int] = [:]
    var referenceLabels: Set<String> { Set(referenceCounts.keys) }
    private(set) var outline = [Section]()
    private(set) var locations = [Section]()
    private var length = 0
    private(set) var bodyRange = NSRange()
    var end: Int { max(0, length - 1) }
    var searchable: NSRange {
        let start = runs.first(where: { $0.style == .title })?.range.location ?? 0
        let finish = runs.first(where: { $0.style == .action })?.range.location ?? length
        return NSRange(location: start, length: max(0, finish - start))
    }

    /// Segment numbers survive omitted Markdown fences and extra PDF page labels.
    func scope(for target: ReadingSearchTarget) -> NSRange? {
        guard target.sourceID == sourceID else { return nil }
        guard let index = target.segmentIndex else { return bodyRange }
        return runs.first(where: { $0.segmentIndex == index })?.range
    }

    static func initialSource(_ entry: Entry, mark: ReadingMark?, query: String) -> UUID? {
        let doc = entry.doc
        let q = ReadingPolicy.query(query)
        if !q.isEmpty {
            if doc.body.localizedCaseInsensitiveContains(q) { return nil }
            if let match = doc.sources.first(where: { src in
                src.segments.contains { $0.text.localizedCaseInsensitiveContains(q) }
            }) { return match.id }
        }
        if let mark { return mark.source }
        return doc.body.clean.isEmpty && doc.sources.count == 1 ? doc.sources.first?.id : nil
    }

    init(entry: Entry, sourceID: UUID?) {
        entryKey = entry.id
        entryModified = entry.doc.modified
        let doc = entry.doc
        let source = doc.sources.first { $0.id == sourceID }
        self.sourceID = source?.id
        append("更新于 \(doc.modified.formatted(Desktop.dateFormat))　·　\(entry.mode.label)", .info)
        append(doc.title, .title)
        if let source {
            addOriginal(source)
        } else {
            let available = doc.references.isEmpty ? Set<UUID>() : Set(entry.library.documents.lazy.map(\.id))
            let targets = doc.references.compactMapValues { id -> EntryKey? in
                guard id != doc.id, available.contains(id) else { return nil }
                return EntryKey(library: entry.library.id, document: id)
            }
            let bodyStart = length
            for item in Paragraph.parse(doc.body) {
                switch item.role {
                case .heading: appendProse(item, .heading, targets: targets, depth: item.level)
                case .body:
                    if let ref = ClippingMarkdown.reference(in: item.text) {
                        append(ref.title, .citation, link: .document(ref.key))
                    } else if let quote = item.blockQuote {
                        appendProse(quote, .quote, targets: targets)
                    } else {
                        appendProse(item, .body, targets: targets)
                    }
                case .code: append(item.text, .code, language: item.language)
                }
            }
            bodyRange = NSRange(location: bodyStart, length: length - bodyStart)
            if !doc.sources.isEmpty {
                let snippets = doc.body.clean.isEmpty
                append(snippets && doc.sources.contains(where: { !$0.segments.isEmpty }) ? "原文摘录" : "参考资料", .heading, depth: 1)
                for source in doc.sources {
                    if source.segments.isEmpty {
                        append(source.name + " · 预览原件　›", .reference, link: .preview(source.id))
                        continue
                    }
                    append(source.name + " · \(source.segments.count) 段　›", .reference, link: .original(source.id))
                    if snippets {
                        for part in source.segments.prefix(Policy.pointsPerSource) {
                            let prefix = part.text.prefix(Policy.excerptLength)
                            let raw = String(prefix) + (prefix.endIndex == part.text.endIndex ? "" : "…")
                            let label = ReadingPolicy.markdown.contains((source.name as NSString).pathExtension.lowercased())
                                ? Paragraph.heading(raw)?.text ?? raw : raw
                            append(label, .excerpt)
                            append(part.locator, .locator, link: .excerpt(source.id, part.locator))
                        }
                    }
                }
            } else if entry.mode.writable {
                append("补充资料", .action, link: .edit)
            }
            if entry.mode.writable && (!doc.body.clean.isEmpty || doc.sources.contains(where: { !$0.segments.isEmpty })) {
                append("预览 Codex 整理内容", .action, link: .summary)
            }
        }
    }

    /// Keep text and paragraph runs unchanged. TextKit, search and clipping anchors all use rendered UTF-16 offsets.
    private mutating func appendProse(_ item: Paragraph, _ style: Style, targets: [String: EntryKey], depth: Int? = nil) {
        if item.text.rangeOfCharacter(from: Self.richTextMarkers) == nil {
            append(item.text, style, depth: depth)
            return
        }
        let start = length
        let formatted = item.styled
        append(item.text, style, formatted: formatted, depth: depth)
        let original = WikiLinks.spans(in: item.text)
        guard !original.isEmpty else {
            // A grid must never cover a clickable wiki link. Keep the page's
            // existing text, including offsets used by clippings and search.
            if style == .body, let tables = MarkdownGrid.reading(item.text, display: formatted, offset: start) {
                grids.append(contentsOf: tables)
            }
            return
        }
        let display = WikiLinks.spans(in: String(formatted.characters))
        var code = [NSRange]()
        var offset = 0
        for segment in formatted.runs {
            let count = String(formatted[segment.range].characters).utf16.count
            if segment.foundation.inlinePresentationIntent?.contains(.code) == true {
                code.append(NSRange(location: offset, length: count))
            }
            offset += count
        }
        var cursor = 0
        let visible = display.filter { span in
            while cursor < code.count, NSMaxRange(code[cursor]) <= span.range.location { cursor += 1 }
            return cursor == code.count || NSIntersectionRange(span.range, code[cursor]).length == 0
        }
        // Different Markdown labels can render identically. Bind in source order only when unambiguous.
        guard original.count == visible.count else { return }
        for (source, span) in zip(original, visible) {
            let label = source.label
            referenceCounts[label, default: 0] += 1
            guard let key = targets[label] else { continue }
            let range = NSRange(location: start + span.range.location, length: span.range.length)
            documentLinks.append(DocumentLink(headingDepth: depth, range: range, key: key))
        }
    }

    func link(at offset: Int) -> ReadingLink? {
        guard offset >= 0, offset < length else { return nil }
        if let inline = documentLinks.first(where: { NSLocationInRange(offset, $0.range) }) {
            return .document(inline.key)
        }
        return runs.first(where: { NSLocationInRange(offset, $0.range) })?.link
    }

    private mutating func addOriginal(_ source: Source) {
        guard !source.segments.isEmpty else {
            append(source.name + " · 预览原件　›", .reference, link: .preview(source.id))
            append(source.supportsRecognition ? "此原件没有文字层，可使用本机文字识别。" : "此附件没有可提取的文字，仍可按文件名查找。", .info)
            return
        }
        let ext = (source.name as NSString).pathExtension.lowercased()
        let markdown = ReadingPolicy.markdown.contains(ext)
        let pdf = ext == Policy.pdfExtension
        var fence: WikiLinks.Fence?
        var language: String?
        for (index, part) in source.segments.enumerated() {
            if markdown {
                let content = part.text.drop(while: WikiLinks.indentation.contains)
                if let current = fence {
                    if current.ends(at: content) { fence = nil; language = nil; continue }
                } else if let opening = WikiLinks.Fence(content) {
                    fence = opening
                    language = CodeSyntax.language(content)
                    continue
                }
            }
            let position = length
            locations.append(.init(id: position, label: part.locator, depth: 1))
            if pdf {
                append(part.locator, .locator, depth: 1)
                append(part.text, .body, segmentIndex: index)
            } else if fence != nil {
                append(part.text, .code, segmentIndex: index, language: language)
            } else if markdown, let section = Paragraph.heading(part.text) {
                let title = Paragraph(id: index, text: section.text, role: .heading)
                append(title.text, .heading, formatted: title.styled, depth: section.depth, segmentIndex: index)
            } else if markdown {
                let display = part.text.hasPrefix("- ") ? "• " + part.text.dropFirst(2) : part.text
                let inline = display.contains(where: { "*_\u{60}~".contains($0) })
                let content = inline ? Paragraph(id: index, text: display, role: .body).styled : nil
                append(display, .body, formatted: content, segmentIndex: index)
            } else {
                append(part.text, .body, segmentIndex: index)
            }
            if !pdf && !markdown && index.isMultiple(of: ReadingPolicy.outlineInterval) {
                outline.append(.init(id: position, label: part.locator, depth: 1))
            }
        }
        if locations.isEmpty {
            for (index, part) in source.segments.enumerated() {
                locations.append(.init(id: length, label: part.locator, depth: 1))
                append(part.text, .code, segmentIndex: index)
            }
        }
        if outline.isEmpty {
            outline = locations.enumerated().compactMap { $0.offset.isMultiple(of: ReadingPolicy.outlineInterval) ? $0.element : nil }
        }
    }

    private mutating func append(_ raw: String, _ style: Style, formatted: AttributedString? = nil,
                                 depth: Int? = nil, link: ReadingLink? = nil, segmentIndex: Int? = nil, language: String? = nil) {
        let display = formatted.map { String($0.characters) } ?? raw
        if let depth { outline.append(Section(id: length, label: display, depth: depth)) }
        let range = NSRange(location: length, length: display.utf16.count)
        // Keep every source segment independently addressable. A skipped
        // fence separates adjacent panels even when both use the same language.
        let continues = segmentIndex.map { index in
            style == .code && runs.last?.style == .code && index > .zero && runs.last?.segmentIndex == index - 1
        } ?? false
        runs.append(.init(style: style, depth: depth, range: range, formatted: formatted,
                          link: link, segmentIndex: segmentIndex, language: language, continuesCode: continues))
        text.append(display)
        text.append(ReadingPolicy.separator)
        length = NSMaxRange(range) + ReadingPolicy.separator.utf16.count
    }

    func location(at offset: Int) -> String? {
        var lower = 0, upper = locations.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if locations[mid].id > offset { upper = mid } else { lower = mid + 1 }
        }
        return locations.isEmpty ? nil : locations[max(0, lower - 1)].label
    }
}

struct ReadingMatches: Equatable {
    var ranges = [NSRange]()
    var truncated = false

    static func find(_ raw: String, in text: String, scope: NSRange? = nil) -> Self {
        let q = ReadingPolicy.query(raw)
        guard !q.isEmpty else { return Self() }
        let haystack = text as NSString
        let span = scope ?? NSRange(location: 0, length: haystack.length)
        guard span.location >= 0, span.location <= haystack.length,
              span.length >= 0, span.length <= haystack.length - span.location else { return Self() }
        var result = Self()
        var start = span.location
        let end = NSMaxRange(span)
        while start < end {
            if Task.isCancelled { return Self() }
            let search = NSRange(location: start, length: end - start)
            let range = haystack.range(of: q, options: .caseInsensitive, range: search, locale: .current)
            guard range.location != NSNotFound, range.length > 0 else { break }
            if result.ranges.count == ReadingPolicy.matchLimit { result.truncated = true; break }
            result.ranges.append(range)
            start = NSMaxRange(range)
        }
        return result
    }

    func next(from index: Int, backward: Bool) -> Int {
        guard !ranges.isEmpty, ranges.indices.contains(index) else { return 0 }
        let count = ranges.count
        return (index + (backward ? count - 1 : 1)) % count
    }
}
