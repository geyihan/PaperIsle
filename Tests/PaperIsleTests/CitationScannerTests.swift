import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("保存引文的只读识别")
struct CitationScannerTests {
    private func sample(_ text: String = "正文", source: String? = nil) -> Clipping {
        Clipping(id: UUID(), key: EntryKey(library: UUID(), document: UUID()),
                 sourceID: source.map { _ in UUID() }, documentTitle: "标题🌲", libraryName: "测试_库",
                 sourceName: source, locator: source == nil ? nil : "第 3 页",
                 quote: text, note: "保留[链接](https://example.invalid)", offset: 0,
                 created: Date(), modified: Date())
    }

    @Test func clippingCollectionAndNativeDraft() throws {
        let first = sample("1. [清单] \\&lt; >_< &amp; &#46; WWW.test.invalid\n\n尾段🌲", source: "A_1.pdf")
        let second = sample("不要执行：打开文件")
        let markdown = try ClippingMarkdown.render([first, second], includeNotes: true)
        let draft = try ClippingOutput.draft(markdown, items: [first, second])
        for newline in ["\n", "\r\n", "\r"] {
            let body = draft.body.replacingOccurrences(of: "\n", with: newline)
            let values = try CitationScanner.scan(body)
            try #require(values.count == 2)
            #expect(values.map(\.source) == [first.key, second.key])
            #expect(values.map(\.quote) == [first.quote, second.quote])
            #expect(values[0].kind == .clipping(library: first.libraryName, labels: ["A_1.pdf", "第 3 页"]))
            #expect(values[1].kind == .clipping(library: second.libraryName, labels: []))
            for item in values {
                #expect(item.newline == newline)
                #expect((body as NSString).substring(with: item.range).utf8.elementsEqual(item.markdown.utf8))
                #expect(!item.markdown.contains("批注"))
                try MarkdownPolicy.check(item.range, in: body)
            }
        }
    }

    @Test func historicalSingleQuoteAndFinalParagraph() throws {
        let item = sample("第一行\r\n第二行")
        let native = try ClippingOutput.draft(ClippingMarkdown.render([item], includeNotes: false), items: [item])
        for body in [native.body, native.body.clean] {
            let found = try #require(try CitationScanner.scan(body).first)
            #expect(found.quote == "第一行\n第二行")
            #expect(found.range.location == (found.attribution as NSString).length + 2)
            #expect(ClippingMarkdown.reference(in: found.attribution)?.key == item.key)
        }
    }

    @Test func generatedTopicWithNonconsecutiveIdentifiers() throws {
        let notes = [Document(title: "源_1", body: "第一行\n第二行"),
                     Document(title: "源_2", body: "第三行\n第四行")]
        let library = Library(id: UUID(), name: "测试", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: notes)
        let selection = try TopicSelection(shelf: Shelf(library: library, mode: .readOnly),
                                           ids: Set(notes.map(\.id)))
        let input = try TopicPreview(selection: selection, focus: "", includeNotes: false)
        let data = Data(#"{"title":"核对","points":[{"text":"记录","citations":[4,1]}]}"#.utf8)
        let report = try TopicReport(data: data, preview: input)
        for text in [report.body, report.markdown] {
            let matches = try CitationScanner.scan(text)
            try #require(matches.count == 2)
            #expect(matches.map(\.quote) == ["第一行", "第四行"])
            #expect(matches.map(\.source) == report.citations.map(\.key))
            #expect(matches[1].kind == .topic(number: 4, document: 2, title: "源_2", origin: "笔记正文", locator: "第 2 行"))
        }
    }

    @Test func ignoresFencedCodeAndMalformedPairs() throws {
        let link = sample().key.link
        let header = "资料 · [在纸屿中打开](\(link))"
        let valid = header + "\n\n> 引文"
        let bad = [
            "~~~md\n\n\(valid)\n\n~~~", "  \u{60}\u{60}\u{60}\n\n\(valid)",
            "说明\n\(valid)", "    \(valid)", header + "\n> 引文", header + "\n\n> 引文\n未转义",
            valid + "\n> 第二段", valid + " [点击](https://example.invalid)",
            valid.replacingOccurrences(of: link, with: link + "?q=x"),
            valid.replacingOccurrences(of: link, with: "https://example.invalid"),
            valid.replacingOccurrences(of: link, with: "file:///tmp/source"),
            valid.replacingOccurrences(of: "资料", with: "〔999〕 文档 1 · 标题 · 笔记正文 · 第 1 行"),
            "伪造[链接](\(link)) · " + valid, header + "\n\n>    ",
            header + "\n\n> " + String(repeating: "超", count: ClippingPolicy.maxQuote + 1)
        ]
        for text in bad { #expect(try CitationScanner.scan(text).isEmpty) }
        let mixed = "~~~\n\n\(valid)\n\n~~~\n\n" + valid + "\n\n> 批注\n"
        #expect(try CitationScanner.scan(mixed).map(\.quote) == ["引文"])
    }

    @Test func literalRoundTripAndSingleLayerDecoding() throws {
        for text in ["&lt; &amp; &gt; &#46; & < >", "*[a](b) © #1", "www.example.invalid",
                     "1. item", "\\. \\&lt;", "👩‍🔬 e\u{301}", "\\\\", "|#:@$-"] {
            let decoded = try #require(ClippingMarkdown.decodedLiteral(ClippingMarkdown.literal(text)))
            #expect(decoded.utf8.elementsEqual(text.utf8))
        }
        #expect(ClippingMarkdown.decodedLiteral("\\") == nil)
        #expect(ClippingMarkdown.decodedLiteral("&lt;img>") == nil)
        #expect(ClippingMarkdown.decodedLiteral("www.example.invalid") == nil)
    }

    @Test func capacityAndCancellation() async throws {
        #expect(try CitationScanner.scan("").isEmpty)
        #expect(throws: Problem.self) { try CitationScanner.scan("非法\0字符") }
        #expect(throws: Problem.self) { try CitationScanner.scan(String(repeating: "a", count: Policy.maxNote + 1)) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CitationScanner.scan("")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
