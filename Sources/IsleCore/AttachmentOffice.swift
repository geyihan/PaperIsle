import Foundation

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

    func extract(_ data: Data) throws -> [Segment] {
        let archive = try AttachmentArchive(data)
        let reader = OfficeXML(self)
        try reader.parse(.types, data: archive.read(OfficeXML.types))
        try reader.parse(.main, data: archive.read(main.path))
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
    private static let limit = Problem("Office 文档的可提取文字、段落或结构超限，请拆分后再导入。")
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
    private var part = Part.types
    private var number = 0
    private var depth = 0, elements = 0, suppressAt = 0
    private var rootFound = false, matchesType = false, hasBody = false
    private var strings = [String](), stringBytes = 0
    private var collecting = false, buffer = "", bufferBytes = 0
    private var cellType = "", cells = [String](), rowNumber = 0, rowBytes = 0
    private var paragraphs = 0
    private var extractedBytes = 0, characters = 0
    private var failure: Error?
    private(set) var segments = [Segment]()

    init(_ format: OfficeFormat) { self.format = format }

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
        guard ok, parser.parserError == nil, depth == 0, rootFound,
              part != .types || matchesType,
              part != .main || format != .word || hasBody else { throw Self.invalid }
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
            if name == Tag.paragraph { clearBuffer() }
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
        case .main where format == .word, .slide:
            guard name == Tag.paragraph else { return }
            paragraphs += 1
            let prefix = part == .slide ? "幻灯片 \(number) · " : ""
            add(buffer, locator: prefix + "第 \(paragraphs) 段", parser: parser)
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
        bufferBytes += text.utf8.count
        guard bufferBytes <= Policy.maxRecord else { fail(parser, Self.limit); return }
        buffer.append(text)
    }

    private func add(_ raw: String, locator: String, parser: XMLParser) {
        let text = raw.clean
        guard !text.isEmpty else { return }
        extractedBytes += text.utf8.count
        characters += text.count
        guard extractedBytes <= Policy.maxRecord, characters <= Policy.maxText, segments.count < Policy.maxSegments,
              text.rangeOfCharacter(from: LibraryFormat.badText) == nil else { fail(parser, Self.limit); return }
        segments.append(.init(locator: locator, text: text))
    }
}
