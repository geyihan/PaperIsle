import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ClippingMarkdownTests {
    private func sample(_ title: String = "交接记录", source: String? = "手册.pdf",
                        quote: String = "第一段\r\n第二段", note: String = "内部核对") -> Clipping {
        Clipping(id: UUID(), key: EntryKey(library: UUID(), document: UUID()),
                 sourceID: source == nil ? nil : UUID(), documentTitle: title,
                 libraryName: "项目资料", sourceName: source, locator: source == nil ? nil : "第 7 页",
                 quote: quote, note: note, offset: 14, created: Date(), modified: Date())
    }

    @Test func singleQuotePreservesSourceAndExcludesPrivateData() throws {
        let item = sample()
        let document = try ClippingMarkdown.render([item], includeNotes: false)
        #expect(document.hasPrefix("# 交接记录\n\n项目资料 · 手册.pdf · 第 7 页"))
        #expect(document.contains("[在纸屿中打开](\(item.key.link))"))
        #expect(document.hasSuffix("> 第一段  \n> 第二段\n"))
        #expect(!document.contains(item.note))
        #expect(!document.contains(item.id.uuidString))
        let source = try #require(item.sourceID)
        #expect(!document.contains(source.uuidString))
    }

    @Test func collectionRespectsOrderAndNoteChoice() throws {
        let first = sample("最新记录", source: nil, note: " \t")
        let second = sample("上一份记录", note: "待办\n复查")
        let document = try ClippingMarkdown.render([first, second], includeNotes: true)
        #expect(document.hasPrefix("# 阅读摘录\n\n## 1. 最新记录\n\n项目资料 · ["))
        #expect(document.contains("## 2. 上一份记录"))
        #expect(document.components(separatedBy: "**批注**").count == 2)
        #expect(document.contains("待办  \n复查"))
        #expect(document.contains(first.key.link) && document.contains(second.key.link))
    }

    @Test func untrustedMarkdownIsRenderedAsText() throws {
        let item = sample("[示例](https://invalid.example)", quote: "<img src=x>\n![图](file:///tmp/image)\n# 标题",
                          note: "WWW.example.net\n1. 检查\nperson@example.net")
        let document = try ClippingMarkdown.render([item], includeNotes: true)
        #expect(!document.contains("<img"))
        #expect(!document.contains("https://"))
        #expect(!document.contains("file://"))
        #expect(!document.contains("WWW.example.net"))
        #expect(!document.contains("person@example.net"))
        #expect(document.contains("&lt;img src=x&gt;"))
        #expect(document.contains("> \\# 标题"))
        #expect(document.contains("1\\. 检查"))
        #expect(document.components(separatedBy: "](").count == 2)
    }

    @Test func rejectsInvalidOrDuplicateSelections() {
        let item = sample()
        let oversized = sample(quote: String(repeating: "字", count: ClippingPolicy.maxQuote + 1))
        let excess = Array(repeating: item, count: ClippingPolicy.maxItems + 1)
        for values in [[], [item, item], [sample(quote: "  ")], [oversized], excess] {
            #expect(throws: Problem.self) { try ClippingMarkdown.render(values, includeNotes: false) }
        }
    }
}
