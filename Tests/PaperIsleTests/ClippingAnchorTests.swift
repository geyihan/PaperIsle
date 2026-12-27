import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ClippingAnchorTests {
    private let pdf = Source(name: "材料.pdf", digest: LibraryFormat.sha(Data("pdf".utf8)), segments: [
        Segment(locator: "第 2 页", text: "起点"),
        Segment(locator: "第 6 页", text: "终点")
    ])
    private let text = Source(name: "另一份.md", digest: "markdown", segments: [
        Segment(locator: "第 9 行", text: "## 原文标题"),
        Segment(locator: "第 13 行", text: "终点")
    ])

    private func make(_ body: String, sources: [Source] = [], editing old: Entry? = nil) -> Entry {
        var doc = old?.doc ?? Document(title: "测试文档", body: body)
        doc.body = body
        doc.sources = sources
        if old != nil { doc.modified.addTimeInterval(1) }
        let library = Library(id: old?.library.id ?? UUID(), name: "我的笔记", revision: UUID(),
                              root: Desktop.myLibrary, documents: [doc])
        return Entry(library: library, mode: .local, doc: doc)
    }

    private func range(_ phrase: String, in page: ReadingPage) throws -> NSRange {
        let span = (page.text as NSString).range(of: phrase, options: .literal)
        try #require(span.location != NSNotFound)
        return span
    }

    @Test func capturesRenderedSelectionAndActualHeading() throws {
        let entry = make("## **章节**\n\n前言  𠀀 e\u{301}  后续\n\n~~~\n代码\n~~~")
        let page = ReadingPage(entry: entry, sourceID: nil)
        let padded = try range("  𠀀 e\u{301}  ", in: page)
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: padded)
        let clean = try range("𠀀 e\u{301}", in: page)
        #expect(item.offset == clean.location)
        #expect(item.quote == "𠀀 e\u{301}")
        #expect(item.locator == "章节")
        #expect(item.sourceID == nil && item.sourceName == nil)
        #expect(item.key == entry.id && item.modified == entry.doc.modified)
        let code = try ClippingAnchor.capture(entry: entry, page: page, selection: range("代码", in: page))
        let heading = try ClippingAnchor.capture(entry: entry, page: page, selection: range("章节", in: page))
        let positions = ClippingAnchor.locateAll([item, code, heading], entry: entry, page: page)
        #expect(positions.map(\.location) == [clean.location, code.offset, heading.offset])
    }

    @Test func rejectsInvalidUnicodeAndOversizedSelections() throws {
        let body = String(repeating: "文", count: ClippingPolicy.maxQuote + 1)
        let entry = make("𠀀 e\u{301}  空白\n\n" + body)
        let page = ReadingPage(entry: entry, sourceID: nil)
        let start = try range("𠀀 e\u{301}", in: page).location
        let invalid = [
            NSRange(location: -1, length: 1),
            NSRange(location: start, length: -1),
            NSRange(location: 1, length: Int.max),
            NSRange(location: NSNotFound, length: 1),
            NSRange(location: start, length: 0),
            NSRange(location: start, length: 1),
            NSRange(location: start + 1, length: 1),
            NSRange(location: start + 3, length: 1),
            try range("  ", in: page),
            try range(body, in: page)
        ]
        for span in invalid {
            #expect(throws: Problem.self) { try ClippingAnchor.capture(entry: entry, page: page, selection: span) }
        }
    }

    @Test func excludesInterfaceLabelsAndRetainsPDFPageNumber() throws {
        let entry = make("", sources: [pdf, text])
        let article = ReadingPage(entry: entry, sourceID: nil)
        for phrase in ["更新于", "测试文档", "原文摘录", "材料.pdf", "预览 Codex", "起点"] {
            let span = try range(phrase, in: article)
            #expect(throws: Problem.self) { try ClippingAnchor.capture(entry: entry, page: article, selection: span) }
        }
        let page = ReadingPage(entry: entry, sourceID: pdf.id)
        let crossPage = try range("起点\n第 6 页\n终点", in: page)
        #expect(throws: Problem.self) { try ClippingAnchor.capture(entry: entry, page: page, selection: crossPage) }
        let target = try range("终点", in: page)
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: target)
        #expect(item.sourceID == pdf.id && item.sourceName == pdf.name)
        #expect(item.locator == "第 6 页")
        #expect(item.pdfAnchor?.number == 6 && item.pdfAnchor?.offset == 0)
        #expect(ClippingAnchor.locate(item, entry: entry, page: page) == target)
        let other = ReadingPage(entry: entry, sourceID: text.id)
        #expect(ClippingAnchor.locate(item, entry: entry, page: other) == nil)
        let line = try ClippingAnchor.capture(entry: entry, page: other, selection: range("终点", in: other))
        #expect(line.locator == "第 13 行")
    }

    @Test func movesOnlyToUnambiguousBodyAfterEdits() throws {
        let entry = make("测试文档\n\n重复文字")
        let page = ReadingPage(entry: entry, sourceID: nil)
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: range("重复文字", in: page))
        let updated = make("新插入的段落\n\n重复文字", editing: entry)
        let revised = ReadingPage(entry: updated, sourceID: nil)
        let target = try range("重复文字", in: revised)
        #expect(target.location != item.offset)
        #expect(ClippingAnchor.locate(item, entry: updated, page: revised) == target)
        #expect(ClippingAnchor.locate(item, entry: updated, page: page) == nil)
        let unrelated = make(entry.doc.body)
        #expect(ClippingAnchor.locate(item, entry: unrelated, page: ReadingPage(entry: unrelated, sourceID: nil)) == nil)
        #expect(throws: Problem.self) { try ClippingAnchor.capture(entry: entry, page: revised, selection: target) }
        for body in ["已移除", entry.doc.body + "\n\n重复文字"] {
            let after = make(body, editing: entry)
            #expect(ClippingAnchor.locate(item, entry: after, page: ReadingPage(entry: after, sourceID: nil)) == nil)
        }
    }

    @Test func handlesOverlappingRepeatsAndMultiParagraphCapture() throws {
        let entry = make("aaa\n\n乙")
        let page = ReadingPage(entry: entry, sourceID: nil)
        let span = try range("aa", in: page)
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: span)
        #expect(ClippingAnchor.locate(item, entry: entry, page: page) == span)
        let multi = try ClippingAnchor.capture(entry: entry, page: page, selection: range("aa\n乙", in: page))
        let changed = make("aaa\n\n乙\n\n新增内容", editing: entry)
        let revised = ReadingPage(entry: changed, sourceID: nil)
        let unique = try range("aa\n乙", in: revised)
        #expect(ClippingAnchor.locateAll([item, multi], entry: changed, page: revised) == [unique])
    }
}
