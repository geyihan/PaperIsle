import Foundation
import OSLog

/// Text extraction reads OOXML parts as XML, never opens an Office application,
/// evaluates a formula, resolves an external relationship or writes ZIP entries to disk.
enum OfficeFormat: String, CaseIterable {
    case word = "docx", workbook = "xlsx", slides = "pptx"

    fileprivate var main: (path: String, type: String, element: String) {
        let prefix = "application/vnd.openxmlformats-officedocument."
        switch self {
        case .word: return ("word/document.xml", prefix + "wordprocessingml.document.main+xml", "document")
        case .workbook: return ("xl/workbook.xml", prefix + "spreadsheetml.sheet.main+xml", "workbook")
        case .slides: return ("ppt/presentation.xml", prefix + "presentationml.presentation.main+xml", "presentation")
        }
    }

    func extract(_ data: Data, origin: AttachmentFormat.Origin = .newImport) throws -> [Segment] {
        let archive = try AttachmentArchive(data)
        let reader = OfficeXML(self)
        let types = try archive.read(OfficeXML.types)
        try reader.parse(.types, data: types)
        let document = try archive.read(main.path)
        let complete: Bool
        do {
            try reader.parse(.main, data: document)
            complete = true
        } catch OfficeXML.Overflow.nestedText {
            complete = false
        }
        let reindex = origin == .legacyReindex || origin == .compactReindex
        if !complete || (reindex && reader.nestedWord) {
            guard origin != .newImport, self == .word else { throw OfficeXML.limit }
            // A mixed library may also contain newer files whose final inner
            // paragraph was counted twice by the old reader. Never exchange a
            // verified result for an invalid one or increase either budget.
            let previous = OfficeXML(self, wordMode: .legacy)
            try previous.parse(.types, data: types)
            do {
                try previous.parse(.main, data: document)
            } catch OfficeXML.Overflow.nestedText {
                guard complete else { throw OfficeXML.limit }
                return reader.segments
            }
            if complete && !previous.reducesIndex(comparedTo: reader) {
                // Old text boxes can cost fewer paragraphs but more bytes, or
                // vice versa. Only after both library passes failed, try the
                // old paragraph boundaries without re-emitting nested text.
                guard origin == .compactReindex, previous.tradesIndexCost(with: reader) else {
                    return reader.segments
                }
                let compact = OfficeXML(self, wordMode: .compact)
                try compact.parse(.types, data: types)
                do {
                    try compact.parse(.main, data: document)
                } catch OfficeXML.Overflow.nestedText {
                    return reader.segments
                }
                guard compact.reducesIndex(comparedTo: reader), compact.reducesIndex(comparedTo: previous)
                else { return reader.segments }
                Policy.logger.warning("Removed repeated nested Word text to fit both existing index limits")
                return compact.segments
            }
            Policy.logger.warning("Used legacy Word text extraction for an existing nested document at the index limit")
            return previous.segments
        }
        if self != .word {
            let names = archive.names
            if self == .workbook, names.contains(OfficeXML.strings) {
                try reader.parse(.shared, data: archive.read(OfficeXML.strings))
            }
            let prefix = self == .workbook ? OfficeXML.sheet : OfficeXML.slide
            // Part numbers identify the original XML, even when a user reorders sheets/slides.
            let parts = names.compactMap { path -> (Int, String)? in
                guard path.hasPrefix(prefix), path.hasSuffix(OfficeXML.suffix),
                      let number = Int(path.dropFirst(prefix.count).dropLast(OfficeXML.suffix.count)),
                      number > 0, String(number) == path.dropFirst(prefix.count).dropLast(OfficeXML.suffix.count)
                else { return nil }
                return (number, path)
            }.sorted { $0.0 < $1.0 }
            guard !parts.isEmpty, parts.count <= Policy.maxPages else { throw OfficeXML.invalid }
            for (number, path) in parts {
                try autoreleasepool {
                    try reader.parse(self == .workbook ? .sheet : .slide, data: archive.read(path), number: number)
                }
            }
        }
        return reader.segments
    }
}

private final class OfficeXML: NSObject, XMLParserDelegate {
    static let types = "[Content_Types].xml", strings = "xl/sharedStrings.xml"
    static let slide = "ppt/slides/slide", sheet = "xl/worksheets/sheet", suffix = ".xml"
    static let invalid = Problem("Office 文档格式不符、内容损坏、含宏或包含不支持的结构。")
    static let limit = Problem("Office 文档的可提取文字、段落或结构超限，请拆分后再导入。")
    enum Overflow: Error { case nestedText }
    private enum Limits {
        static let maxDepth = 128, maxElements = 800_000, maxStrings = 100_000
        static let maxRow = 1_048_576
        static let forbidden = ["<!DOCTYPE", "<!ENTITY"]
        static let activeTypes = ["macroenabled", "vbaproject", "activex", "macrosheet"]
        static let typeNamespace = "http://schemas.openxmlformats.org/package/2006/content-types"
        static let mainNamespaces = ["http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/"]
    }
    enum Part { case types, main, shared, sheet, slide }
    private enum Tag {
        static let override = "Override", type = "ContentType", path = "PartName"
        static let body = "body", paragraph = "p", text = "t", line = "br", tab = "tab"
        static let shared = "si", row = "row", cell = "c", address = "r", value = "v", stringIndex = "s"
        static let skipped = ["del", "moveFrom", "rPh"]
    }
    private let format: OfficeFormat
    enum WordMode { case structured, legacy, compact }
    private let wordMode: WordMode
    private var legacyWord: Bool { wordMode != .structured }
    private(set) var nestedWord = false
    private var part = Part.types
    private var number = 0
    private var depth = 0, elements = 0, suppressAt = 0
    private var rootFound = false, matchesType = false, hasBody = false
    private var strings = [String](), stringBytes = 0
    private var collecting = false, buffer = "", bufferBytes = 0
    private var cellType = "", cells = [String](), rowNumber = 0, rowBytes = 0
    private var paragraphs = 0
    // Word text boxes can start a paragraph inside a still open paragraph.
    // Only open frames and nonempty results are retained, never empty placeholders.
    private var wordStack = [(number: Int, text: String)]()
    private var wordSegments = [Int: Segment]()
    private var extractedBytes = 0, characters = 0
    private var failure: Error?
    private(set) var segments = [Segment]()

    init(_ format: OfficeFormat, wordMode: WordMode = .structured) {
        self.format = format
        self.wordMode = wordMode
    }

    func parse(_ part: Part, data: Data, number: Int = 0) throws {
        try Task.checkCancellation()
        // The accepted subset is UTF-8 XML without DTDs. No external entities are loaded.
        guard !data.isEmpty, !data.contains(0), String(data: data, encoding: .utf8) != nil,
              !Limits.forbidden.contains(where: { data.range(of: Data($0.utf8)) != nil }) else { throw Self.invalid }
        self.part = part
        self.number = number
        depth = 0
        suppressAt = 0
        rootFound = false
        paragraphs = 0
        rowNumber = 0
        clearBuffer()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let ok = parser.parse()
        if let failure { throw failure }
        guard ok, parser.parserError == nil, depth == 0, wordStack.isEmpty, rootFound,
              part != .types || matchesType,
              part != .main || format != .word || hasBody else { throw Self.invalid }
        if !wordSegments.isEmpty {
            // Close order differs from reading order. Walk the bounded XML ordinals once.
            segments = (1...paragraphs).compactMap { wordSegments[$0] }
            wordSegments.removeAll()
        }
    }

    private var expectedRoot: String {
        switch part {
        case .types: return "Types"
        case .main: return format.main.element
        case .shared: return "sst"
        case .sheet: return "worksheet"
        case .slide: return "sld"
        }
    }

    private func fail(_ parser: XMLParser, _ error: Error) {
        failure = error
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI uri: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        elements += 1
        guard !Task.isCancelled else { fail(parser, CancellationError()); return }
        guard depth <= Limits.maxDepth, elements <= Limits.maxElements else { fail(parser, Self.limit); return }
        if depth == 1 {
            guard name == expectedRoot, let uri,
                  part == .types ? uri == Limits.typeNamespace : Limits.mainNamespaces.contains(where: uri.hasPrefix)
            else { fail(parser, Self.invalid); return }
            rootFound = true
        }
        guard suppressAt == 0 else { return }
        if Tag.skipped.contains(name) { suppressAt = depth; return }
        switch part {
        case .types:
            let type = attributes[Tag.type]?.lowercased() ?? ""
            if Limits.activeTypes.contains(where: type.contains) { fail(parser, Self.invalid); return }
            if name == Tag.override && attributes[Tag.path] == "/" + format.main.path {
                guard !matchesType, type == format.main.type else { fail(parser, Self.invalid); return }
                matchesType = true
            }
        case .main where format != .word: break
        case .main, .slide:
            if name == Tag.body { hasBody = true }
            if name == Tag.paragraph {
                if format == .word && !legacyWord {
                    if !wordStack.isEmpty { nestedWord = true }
                    paragraphs += 1
                    wordStack.append((paragraphs, ""))
                    collecting = false
                } else {
                    clearBuffer()
                }
            }
            if name == Tag.text { collecting = true }
            if name == Tag.line || name == Tag.tab { collect(" ", parser) }
        case .shared:
            if name == Tag.shared { clearBuffer() }
            if name == Tag.text { collecting = true }
        case .sheet:
            if name == Tag.row {
                cells.removeAll(keepingCapacity: true)
                rowBytes = 0
                let next = attributes[Tag.address].flatMap(Int.init) ?? rowNumber + 1
                guard (1...Limits.maxRow).contains(next), next > rowNumber else { fail(parser, Self.invalid); return }
                rowNumber = next
            } else if name == Tag.cell {
                clearBuffer()
                cellType = attributes[Tag.text] ?? ""
            } else if name == Tag.text || name == Tag.value { collecting = true }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collecting, suppressAt == 0 { collect(string, parser) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if collecting, suppressAt == 0, let text = String(data: data, encoding: .utf8) { collect(text, parser) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        guard suppressAt == 0 else {
            if depth == suppressAt { suppressAt = 0 }
            return
        }
        if name == Tag.text || name == Tag.value { collecting = false }
        switch part {
        case .main where format == .word && !legacyWord && name == Tag.paragraph:
            guard let paragraph = wordStack.popLast() else { fail(parser, Self.invalid); return }
            bufferBytes -= paragraph.text.utf8.count
            add(paragraph.text, locator: "第 \(paragraph.number) 段", parser: parser, wordNumber: paragraph.number)
        case .main where legacyWord, .slide:
            guard name == Tag.paragraph else { return }
            paragraphs += 1
            let prefix = part == .slide ? "幻灯片 \(number) · " : ""
            add(buffer, locator: prefix + "第 \(paragraphs) 段", parser: parser)
            if wordMode == .compact { clearBuffer() }
        case .shared where name == Tag.shared:
            stringBytes += bufferBytes
            guard strings.count < Limits.maxStrings, stringBytes <= Policy.maxRecord else { fail(parser, Self.limit); return }
            strings.append(buffer)
        case .sheet where name == Tag.cell:
            var content = buffer
            if cellType == Tag.stringIndex, !content.clean.isEmpty {
                guard let index = Int(content.clean), strings.indices.contains(index) else { fail(parser, Self.invalid); return }
                content = strings[index]
            }
            rowBytes += content.utf8.count
            guard rowBytes <= Policy.maxRecord else { fail(parser, Self.limit); return }
            if !content.isEmpty { cells.append(content) }
        case .sheet where name == Tag.row:
            add(cells.joined(separator: " · "), locator: "工作表 \(number) · 第 \(rowNumber) 行", parser: parser)
        default: break
        }
    }

    private func clearBuffer() {
        collecting = false
        buffer = ""
        bufferBytes = 0
    }

    private func collect(_ text: String, _ parser: XMLParser) {
        if format == .word, !legacyWord, wordStack.isEmpty { return }
        // All unfinished Word paragraphs share the same byte allowance.
        bufferBytes += text.utf8.count
        guard bufferBytes <= Policy.maxRecord else { textOverflow(parser); return }
        if let index = wordStack.indices.last {
            wordStack[index].text.append(text)
        } else {
            buffer.append(text)
        }
    }

    private func textOverflow(_ parser: XMLParser) {
        if nestedWord || legacyWord { fail(parser, Overflow.nestedText) }
        else { fail(parser, Self.limit) }
    }

    func reducesIndex(comparedTo other: OfficeXML) -> Bool {
        segments.count <= other.segments.count && extractedBytes <= other.extractedBytes &&
            (segments.count < other.segments.count || extractedBytes < other.extractedBytes)
    }

    func tradesIndexCost(with other: OfficeXML) -> Bool {
        (segments.count < other.segments.count && extractedBytes > other.extractedBytes) ||
        (segments.count > other.segments.count && extractedBytes < other.extractedBytes)
    }

    private func add(_ raw: String, locator: String, parser: XMLParser, wordNumber: Int? = nil) {
        let text = raw.clean
        guard !text.isEmpty else { return }
        extractedBytes += text.utf8.count
        characters += text.count
        guard text.rangeOfCharacter(from: LibraryFormat.badText) == nil else { fail(parser, Self.limit); return }
        guard extractedBytes <= Policy.maxRecord, characters <= Policy.maxText,
              segments.count + wordSegments.count < Policy.maxSegments else { textOverflow(parser); return }
        let segment = Segment(locator: locator, text: text)
        if let wordNumber { wordSegments[wordNumber] = segment }
        else { segments.append(segment) }
    }
}
