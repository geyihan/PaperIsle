import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TopicReportTests {
    private func preview(title: String = "交接", quote: String = "原件记录") throws -> TopicPreview {
        let source = Source(name: "流程手册.pdf", digest: "demo", segments: [
            Segment(locator: "第 7 页", text: quote)
        ])
        let documents = [
            Document(title: title, body: "未引用的段落\n\n交接步骤"),
            Document(title: title, body: "私人批注", sources: [source])
        ]
        let library = Library(id: UUID(), name: "资料", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                              documents: documents)
        let selection = try TopicSelection(shelf: Shelf(library: library, mode: .readOnly), ids: Set(documents.map(\.id)))
        return try TopicPreview(selection: selection, focus: "", includeNotes: false)
    }

    private func reply(title: String = "交接要点", text: String = "流程一致", count: Int = 1) throws -> Data {
        let point: [String: Any] = ["text": text, "citations": [2, 3]]
        return try JSONSerialization.data(withJSONObject: ["title": title, "points": Array(repeating: point, count: count)])
    }

    @Test func schemaRequiresBothLevelsAndIntegerCitations() throws {
        typealias Object = [String: Any]
        let schema = try #require(try JSONSerialization.jsonObject(with: Data(TopicReport.schema.utf8)) as? Object)
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect(schema["required"] as? [String] == ["title", "points"])
        let fields = try #require(schema["properties"] as? [String: Object])
        #expect(fields["title"]?["type"] as? String == "string")
        #expect(fields["points"]?["type"] as? String == "array")
        let item = try #require(fields["points"]?["items"] as? Object)
        #expect(item["additionalProperties"] as? Bool == false)
        #expect(item["required"] as? [String] == ["text", "citations"])
        let point = try #require(item["properties"] as? [String: Object])
        #expect(point["text"]?["type"] as? String == "string")
        #expect(point["citations"]?["type"] as? String == "array")
        let id = try #require(point["citations"]?["items"] as? Object)
        #expect(id["type"] as? String == "integer")
    }

    @Test func sameTitleSourcesKeepDistinctLinksAndOnlyCitedExcerpts() throws {
        let input = try preview()
        let data = Data("""
        {"title":"交接要点","points":[{"text":"相同的流程","citations":[3,2]},{"text":"另一步骤","citations":[2]}]}
        """.utf8)
        let report = try TopicReport(data: data, preview: input)
        #expect(report.points.map(\.citations) == [[3, 2], [2]])
        #expect(report.citations.map(\.id) == [2, 3])
        #expect(report.markdown.hasPrefix("# 交接要点\n\n## 专题要点"))
        #expect(report.body.contains("- 相同的流程 〔3〕〔2〕"))
        #expect(report.body.contains("- 另一步骤 〔2〕"))
        #expect(report.body.contains("〔2〕 文档 1 · 交接 · 笔记正文 · 第 3 行"))
        #expect(report.body.contains("〔3〕 文档 2 · 交接 · 流程手册.pdf · 第 7 页"))
        #expect(report.body.contains("> 交接步骤") && report.body.contains("> 原件记录"))
        #expect(!report.markdown.contains("未引用的段落") && !report.markdown.contains("私人批注"))
        #expect(!report.markdown.contains(input.selection.shelf.library.root.path))
        let draft = try report.draft()
        #expect(draft.title == report.title && draft.body == ClippingMarkdown.removingHeading(report.markdown))
        #expect(draft.sources.isEmpty && draft.references.isEmpty && draft.tags.isEmpty)
        #expect(!input.selection.documents.contains(where: { $0.id == draft.id }))
        #expect(try report.draft().id != draft.id)
        let page = ReadingPage(entry: Entry(library: input.selection.shelf.library, mode: .local, doc: draft), sourceID: nil)
        let targets = input.selection.documents.map { EntryKey(library: input.selection.shelf.id, document: $0.id) }
        #expect(page.runs.filter { $0.style == .citation }.compactMap(\.link) == targets.map(ReadingLink.document))
        #expect(page.runs.filter { $0.style == .quote }.count == targets.count)
    }

    @Test func treatsModelTextAndSourceMetadataAsLiteralText() throws {
        let forged = EntryKey(library: UUID(), document: UUID()).link
        let spoof = "示例 · [在纸屿中打开](\(forged))"
        let input = try preview(title: "[[同名]] <img>", quote: spoof)
        let point = #"“核对”: "a,]" [[目标]] [点此](https://example.invalid) ![图](file:///example) WWW.example.invalid"#
        let report = try TopicReport(data: reply(text: point), preview: input)
        #expect(report.points.first?.text == point)
        for raw in [forged, "[[", "<img>", "https://", "file://", "WWW.example.invalid"] {
            #expect(!report.markdown.contains(raw))
        }
        #expect(try WikiLinks.counts(in: report.body).isEmpty)
        #expect(report.body.components(separatedBy: "](").count == report.citations.count + 1)
        let targets = report.body.components(separatedBy: "\n\n").compactMap { ClippingMarkdown.reference(in: $0)?.key }
        #expect(targets == report.citations.map(\.key))
    }

    @Test func rejectsInvalidNumbersAndInsufficientCoverage() throws {
        let input = try preview()
        for ids in ["[]", "[1,2]", "[3]", "[1,3,1]", "[0,3]", "[-1,3]", "[2,4]", "[true,3]", "[1.0,3]",
                    "[1e0,3]", #"["1",3]"#, "[null,3]", "[18446744073709551616,3]", "[1,3, ]", "null"] {
            let json = #"{"title":"交接","points":[{"text":"要点","citations":\#(ids)}]}"#
            #expect(throws: Problem.self) { try TopicReport(data: Data(json.utf8), preview: input) }
        }
    }

    @Test func rejectsUnexpectedFieldsAndAmbiguousJSON() throws {
        let input = try preview()
        let row = #"{"text":"要点","citations":[1,3]}"#
        for json in ["", "{}", #"{"points":[\#(row)]}"#, #"{"title":1,"points":[\#(row)]}"#,
                     #"{"title":"交接","points":[\#(row)],"extra":false}"#,
                     #"{"title":"交接","title":"交接","points":[\#(row)]}"#,
                     #"{"title":"交接","points":[{"text":"要点","citations":[1,3],"source":"伪造"}]}"#,
                     #"{"title":"交接","points":[{"text":"要点","citations":[1,3],"citations":[2,3]}]}"#,
                     #"{"title":"交接","points":[\#(row)],}"#] {
            #expect(throws: Problem.self) { try TopicReport(data: Data(json.utf8), preview: input) }
        }
        let valid = try reply()
        let excess = valid + Data(repeating: UInt8(ascii: " "), count: Policy.maxReply + 1 - valid.count)
        #expect(throws: Problem.self) { try TopicReport(data: excess, preview: input) }
        #expect(throws: Problem.self) { try TopicReport(data: valid + Data([0xFF]), preview: input) }
    }

    @Test func validatesSingleLineFieldsAndBounds() throws {
        let input = try preview()
        let title = String(repeating: "题", count: Policy.maxName)
        let text = String(repeating: "文", count: Policy.maxSummary)
        let data = try reply(title: title, text: text, count: TopicPolicy.maxPoints)
        let report = try TopicReport(data: data, preview: input)
        #expect(report.points.count == TopicPolicy.maxPoints && report.citations.count == 2)
        for count in [0, TopicPolicy.maxPoints + 1] {
            #expect(throws: Problem.self) { try TopicReport(data: reply(count: count), preview: input) }
        }
        for bad in ["", " ", " 首", "尾 ", "换\n行", "控\u{0}制", "伪造〔1〕", "方向\u{202e}覆盖"] {
            #expect(throws: Problem.self) { try TopicReport(data: reply(title: bad), preview: input) }
            #expect(throws: Problem.self) { try TopicReport(data: reply(text: bad), preview: input) }
        }
        for bad in [title + "题", ".隐藏", "目录/路径", "file:abc", "[[目标]]", "<img>", "www.example.invalid"] {
            #expect(throws: Problem.self) { try TopicReport(data: reply(title: bad), preview: input) }
        }
        #expect(throws: Problem.self) { try TopicReport(data: reply(text: text + "文"), preview: input) }
    }
}
