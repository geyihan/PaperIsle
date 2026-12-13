import AppKit
import Testing
import IsleCore
@testable import PaperIsle

struct DocumentRelationsTests {
    private func entry(_ main: Document, others: [Document]) -> Entry {
        let library = Library(id: UUID(), name: "交付", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [main] + others)
        return Entry(library: library, mode: .readOnly, doc: main)
    }

    @MainActor
    @Test func inlineLinksUseRenderedOffsetsAndLeaveClippingAndSearchUntouched() throws {
        let other = Document(title: "已改名", body: "内容")
        let current = Document(title: "当前", body: """
            ## 方案 [[初稿]]

            𠀀 **说明** [[初稿]] 与 [[初稿]]。

            > 再看 [[初稿]]
            """, references: ["初稿": other.id])
        let sample = entry(current, others: [other])
        let key = EntryKey(library: sample.library.id, document: other.id)
        let page = ReadingPage(entry: sample, sourceID: nil)
        let rendered = ReadingFormat(size: .regular, serif: false, focus: false, dark: false).render(page)
        let hits = ReadingMatches.find("[[初稿]]", in: page.text, scope: page.searchable)
        #expect(rendered.string == page.text)
        #expect(hits.ranges.count == 4)
        #expect(page.documentLinks.map(\.range) == hits.ranges)
        for hit in hits.ranges {
            #expect(page.link(at: hit.location + 1) == .document(key))
            #expect(page.link(at: NSMaxRange(hit)) == nil)
            #expect(rendered.attribute(.link, at: hit.location, effectiveRange: nil) != nil)
        }
        #expect(page.link(at: -1) == nil)
        #expect(page.link(at: Int.max) == nil)
        let selection = try #require(hits.ranges.last)
        let clip = try ClippingAnchor.capture(entry: sample, page: page, selection: selection)
        #expect(clip.quote == "[[初稿]]")
        #expect(ClippingAnchor.locate(clip, entry: sample, page: page) == selection)
    }

    @Test func codeMetadataSourcesAndMissingTargetsAreInert() throws {
        let source = Source(name: "原文.md", digest: "测试", segments: [.init(locator: "第 1 行", text: "[[步骤]]")])
        let real = Document(title: "步骤", body: "内容")
        let similarlyNamed = Document(title: "已删除", body: "不可替代")
        let body = """
        正文 [[步骤]] 和 \u{60}[[步骤]]\u{60}，以及 [[已删除]]、[[未关联]]。

        ~~~swift
        [[步骤]]
        ~~~
        """
        let current = Document(title: "[[步骤]]", body: body, sources: [source],
                               references: ["步骤": real.id, "已删除": UUID()])
        let sample = entry(current, others: [real, similarlyNamed])
        let page = ReadingPage(entry: sample, sourceID: nil)
        #expect(page.documentLinks.count == 1)
        #expect(page.documentLinks.first?.key.document == real.id)
        let event = try #require(page.runs.first { $0.style == .reference })
        #expect(page.link(at: event.range.location) == .original(source.id))
        let original = ReadingPage(entry: sample, sourceID: source.id)
        #expect(original.documentLinks.isEmpty)
        #expect(original.referenceLabels.isEmpty)
        let index = DocumentRelationIndex(sample)
        #expect(index.outgoing.count == 3)
        #expect(index.outgoing.compactMap(\.key).map(\.document) == [real.id])
        #expect(index.outgoing.first { $0.id == "已删除" }?.detail.contains("已移除") == true)
        #expect(index.outgoing.first { $0.id == "未关联" }?.detail.contains("尚未绑定") == true)
    }

    @Test func relationsRespectDocumentIdentityAndLibraryScope() throws {
        let target = Document(title: "新名称", body: "正文")
        let current = Document(title: "本篇", body: "[[旧名称]] [[旧名称]]",
                               attributes: ["项目": "交接"], references: ["旧名称": target.id])
        let inbound = Document(title: "来源", body: "[[本篇]] [[另一称呼]]",
                               references: ["本篇": current.id, "另一称呼": current.id])
        let decoy = Document(title: "旧名称", body: "[[本篇]]", references: ["本篇": UUID()])
        let first = entry(current, others: [target, inbound, decoy])
        let copy = entry(current, others: [decoy])
        let index = DocumentRelationIndex(first)
        #expect(index.attributes.first?.value == "交接")
        #expect(index.outgoing.count == 1)
        #expect(index.outgoing.first?.title == target.title)
        #expect(index.outgoing.first?.key == EntryKey(library: first.library.id, document: target.id))
        #expect(index.incoming.compactMap(\.key) == [EntryKey(library: first.library.id, document: inbound.id)])
        let missing = DocumentRelationIndex(copy)
        #expect(missing.outgoing.count == 1)
        #expect(missing.outgoing.first?.key == nil)
        #expect(missing.incoming.isEmpty)
        #expect(ReadingPage(entry: copy, sourceID: nil).documentLinks.isEmpty)
    }

    @Test func formattingAndInlineCodeNeverRedirectToMatchingDisplayText() {
        let marked = Document(title: "**部署**", body: "粗体标题")
        let plain = Document(title: "部署", body: "普通标题")
        let current = Document(title: "汇总", body: "[[**部署**]] 和 \u{60}[[部署]]\u{60}，再到 [[部署]]",
                               references: [marked.title: marked.id, plain.title: plain.id])
        let page = ReadingPage(entry: entry(current, others: [marked, plain]), sourceID: nil)
        #expect(page.documentLinks.map(\.key.document) == [marked.id, plain.id])
    }
}
