import Darwin
import Foundation
import IsleCore

/// The model can cite only numbers from this exact preview. Titles, links, source
/// locations and quoted words in the reference section are resolved on this Mac.
struct TopicReport: Sendable {
    struct Point: Sendable {
        let text: String
        let citations: [Int]
    }

    private enum Contract {
        static let title = "title", points = "points", text = "text", citations = "citations"
        static let root: Set<String> = [title, points]
        static let point: Set<String> = [text, citations]
        static let invalid = Problem("专题返回格式无效，请重新生成。")
        static let invalidCitation = Problem("专题要点缺少有效引用，或摘录编号重复、超出范围。请重新生成。")
        static let missingDocument = Problem("专题未引用全部所选文档，请调整整理要求或重新生成。")
        static let invalidTitle = Problem("专题标题含路径、链接或不支持的符号，请重新生成。")
        static let markers = CharacterSet(charactersIn: TopicPolicy.markerStart + TopicPolicy.markerEnd)
        static let titleSymbols = CharacterSet(charactersIn: "/\\:[]<>@").union(markers)
        static let website = "www."
        static let titleField = "专题标题", textField = "专题要点"
    }

    enum Format {
        static let points = "专题要点", sources = "原文引用", note = "笔记正文"
        static let separator = ClippingMarkdown.Format.separator, paragraph = ClippingMarkdown.Format.paragraph, space = " "
        static let open = "[在\(Policy.displayName)中打开]"
        static func marker(_ number: Int) -> String { TopicPolicy.markerStart + String(number) + TopicPolicy.markerEnd }
        static func document(_ number: Int) -> String { "文档 \(number)" }
    }

    // Keep the CLI schema structural. Limits and the set of permissible
    // citation numbers depend on the local preview and are checked below.
    static let schema = """
    {"type":"object","additionalProperties":false,"required":["\(Contract.title)","\(Contract.points)"],
     "properties":{"\(Contract.title)":{"type":"string"},"\(Contract.points)":{"type":"array","items":{
       "type":"object","additionalProperties":false,"required":["\(Contract.text)","\(Contract.citations)"],
       "properties":{"\(Contract.text)":{"type":"string"},"\(Contract.citations)":{"type":"array","items":{"type":"integer"}}}
     }}}}
    """

    let title: String
    let points: [Point]
    let citations: [TopicExcerpt]
    let body: String
    let markdown: String

    init(data: Data, preview: TopicPreview) throws {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= Policy.maxReply,
              let raw = String(data: data, encoding: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(json.keys) == Contract.root, let title = json[Contract.title] as? String,
              let rows = json[Contract.points] as? [[String: Any]],
              (TopicPolicy.first...TopicPolicy.maxPoints).contains(rows.count),
              Self.unambiguous(raw, fields: Contract.root.count + Contract.point.count * rows.count)
        else { throw Contract.invalid }
        try PlanPolicy.check(title, Contract.titleField, limit: Policy.maxName)
        // The editor and the on-disk Markdown heading share this unescaped title.
        guard !title.hasPrefix(ImportScan.Limits.dot), title.rangeOfCharacter(from: Contract.titleSymbols) == nil,
              !title.localizedCaseInsensitiveContains(Contract.website),
              MarkdownExport.filename(title).utf8.count <= Int(NAME_MAX) else { throw Contract.invalidTitle }

        let allowed = Set(preview.excerpts.map(\.id))
        let points = try rows.map { try Self.point($0, allowed: allowed) }
        let used = Set(points.flatMap(\.citations))
        let citations = preview.excerpts.filter { used.contains($0.id) }
        let expected = Set(preview.selection.documents.map { EntryKey(library: preview.selection.shelf.id, document: $0.id) })
        guard Set(citations.map(\.key)) == expected else { throw Contract.missingDocument }

        var paragraphs = [MarkdownFormat.section.rawValue + Format.points]
        for point in points {
            let markers = point.citations.map(Format.marker).joined()
            paragraphs.append(MarkdownFormat.list.rawValue + ClippingMarkdown.literal(point.text) + Format.space + markers)
        }
        paragraphs.append(MarkdownFormat.section.rawValue + Format.sources)
        for item in citations {
            try Task.checkCancellation()
            let labels = [Format.document(item.documentNumber), item.title, item.sourceName ?? Format.note, item.locator]
                .map(ClippingMarkdown.literal)
            let link = "\(Format.open)(\(item.key.link))"
            // A standalone attribution paragraph is recognized by the native reader.
            paragraphs.append(Format.marker(item.id) + Format.space + (labels + [link]).joined(separator: Format.separator))
            paragraphs.append(MarkdownFormat.quote.rawValue + ClippingMarkdown.literal(item.text))
        }
        let body = paragraphs.joined(separator: Format.paragraph)
        let markdown = MarkdownFormat.title.rawValue + ClippingMarkdown.literal(title) + Format.paragraph + body
        try MarkdownPolicy.validate(markdown)
        self.title = title
        self.points = points
        self.citations = citations
        self.body = body
        self.markdown = markdown
    }

    /// Foundation accepts trailing commas and silently collapses duplicate keys.
    /// This fixed shape has a known number of fields, excluding punctuation in strings.
    private static func unambiguous(_ raw: String, fields: Int) -> Bool {
        var quoted = false, escaped = false, comma = false, count = 0
        for scalar in raw.unicodeScalars {
            if scalar == "\0" { return false }
            if quoted {
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == "\"" { quoted = false }
            } else if !scalar.properties.isWhitespace {
                if comma && (scalar == "]" || scalar == "}") { return false }
                if scalar == ":" { count += 1 }
                comma = scalar == ","
                quoted = scalar == "\""
            }
        }
        return count == fields
    }

    private static func point(_ row: [String: Any], allowed: Set<Int>) throws -> Point {
        guard Set(row.keys) == Contract.point, let text = row[Contract.text] as? String else {
            throw Contract.invalid
        }
        try PlanPolicy.check(text, Contract.textField, limit: Policy.maxSummary)
        guard text.rangeOfCharacter(from: Contract.markers) == nil,
              let values = row[Contract.citations] as? [Any], !values.isEmpty, values.count <= allowed.count else {
            throw Contract.invalidCitation
        }
        var seen = Set<Int>()
        let ids = try values.map { value in
            // NSNumber also bridges booleans and rounds some numeric conversions.
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), let id = Int(number.stringValue),
                  allowed.contains(id), seen.insert(id).inserted else { throw Contract.invalidCitation }
            return id
        }
        return Point(text: text, citations: ids)
    }

    func draft() throws -> Document {
        try Task.checkCancellation()
        try MarkdownPolicy.validate(body)
        return Document(title: title, body: body)
    }
}
