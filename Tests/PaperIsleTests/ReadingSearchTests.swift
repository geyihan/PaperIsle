import Foundation
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
struct ReadingSearchTests {
    private enum Preview {
        static let term = "case", snippet = "𠀀 Case 后文", highlighted = "Case", fallback = "无匹配"
    }

    @Test("检索预览只在原文命中范围叠加强调和前景色，缺失结果沿用后备文本")
    func previewAttributes() throws {
        let hit = SearchHit(score: .max, term: Preview.term, sourceID: nil,
                            snippet: Preview.snippet, location: Preview.term)
        let value = SearchPreview(hit: hit, library: Preview.term, fallback: Preview.fallback).preview
        let highlighted = value.runs.filter { $0.foundation.inlinePresentationIntent == .stronglyEmphasized }
        let range = try #require(value.range(of: Preview.highlighted))
        #expect(highlighted.map(\.range) == [range])
        #expect(value.runs.filter { $0.swiftUI.foregroundColor == Ink.accent }.map(\.range) == [range])
        let fallback = SearchPreview(hit: nil, library: nil, fallback: Preview.fallback)
        #expect(fallback.preview == AttributedString(Preview.fallback))
    }

    private let markdown = Source(name: "目标.md", digest: "md", segments: [
        Segment(locator: "第 1 行", text: "目标"),
        Segment(locator: "第 2 行", text: "~~~"),
        Segment(locator: "第 3 行", text: "代码"),
        Segment(locator: "第 4 行", text: "~~~"),
        Segment(locator: "第 5 行", text: "## 𠀀 **目标**")
    ])
    private let pdf = Source(name: "报告.pdf", digest: "pdf", segments: [
        Segment(locator: "第 1 页", text: "第 1 页的目标"),
        Segment(locator: "第 1 页", text: "继续第 1 页的目标")
    ])

    private func sample() -> Entry {
        let doc = Document(title: "目标", body: "正文 𠀀 **目标**", sources: [markdown, pdf])
        let library = Library(id: UUID(), name: "测试库", revision: UUID(), root: Desktop.myLibrary, documents: [doc])
        return Entry(library: library, mode: .readOnly, doc: doc)
    }

    private func hit(_ term: String, _ source: UUID? = nil, _ index: Int? = nil) -> SearchHit {
        SearchHit(score: 1, term: term, sourceID: source, snippet: "", location: "", segmentIndex: index)
    }

    private func history() -> ReadingHistory {
        ReadingHistory(file: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    }

    @Test func structuredSearchUsesOnlyPositiveTextForNavigation() async throws {
        let entry = sample()
        let query = try AdvancedQuery("library:测试库 代码 -旧版")
        let hit = try #require(query.evaluator(for: entry.library).match(entry))
        let target = try #require(ReadingSearchTarget(hit, in: entry))
        let session = ReadingSession(entry: entry, history: history(), target: target)
        await session.searchTask?.value
        let range = try #require(session.match)
        #expect(session.source?.id == markdown.id)
        #expect((session.page.text as NSString).substring(with: range) == "代码")
        #expect(session.page.location(at: range.location) == markdown.segments[2].locator)
        let filter = try AdvancedQuery("library:测试库 -旧版")
        let metadata = try #require(filter.evaluator(for: entry.library).match(entry))
        #expect(ReadingSearchTarget(metadata, in: entry) == nil)
    }

    @Test func exactRenderedSegmentThenManualFind() async throws {
        let entry = sample()
        let target = try #require(ReadingSearchTarget(hit("目标", markdown.id, 4), in: entry))
        let session = ReadingSession(entry: entry, history: history(), target: target)
        await session.searchTask?.value
        let match = try #require(session.match)
        #expect(session.source?.id == markdown.id)
        #expect(session.page.location(at: match.location) == markdown.segments.last?.locator)
        #expect(match == (session.page.text as NSString).range(of: "目标", options: .backwards))
        #expect(session.jump.match == match && session.jump.offset == match.location)
        session.perform(.find)
        await session.searchTask?.value
        #expect(session.findText == "目标")
        #expect(session.matches.ranges.count == 3)
        #expect(session.match == match)
        session.perform(.next)
        #expect(session.match != match)
        session.perform(.searchResult, target: target)
        await session.searchTask?.value
        #expect(!session.finding && session.match == match)
    }

    @Test func switchToPdfThenBodySkipsLabelsAndTitle() async throws {
        let entry = sample()
        let session = ReadingSession(entry: entry, history: history())
        let pdfTarget = try #require(ReadingSearchTarget(hit("第 1 页", pdf.id, 1), in: entry))
        session.fromList(pdfTarget)
        await session.searchTask?.value
        #expect(session.source?.id == pdf.id)
        #expect(session.match == (session.page.text as NSString).range(of: "第 1 页", options: .backwards))
        let bodyTarget = try #require(ReadingSearchTarget(hit("目标"), in: entry))
        session.fromList(bodyTarget)
        await session.searchTask?.value
        #expect(session.source == nil)
        let match = try #require(session.match)
        #expect(session.page.runs.first(where: { NSLocationInRange(match.location, $0.range) })?.style == .body)
        #expect(session.matches.ranges == [match])
        session.fromList(nil)
        #expect(session.matches.ranges.isEmpty)
    }

    @Test func invalidOrMetadataOnlyResultsPreserveHistory() throws {
        let entry = sample()
        let saved = history()
        let offset = try #require(ReadingPage(entry: entry, sourceID: pdf.id).locations.last?.id)
        saved.remember(.init(key: entry.id, modified: entry.doc.modified, source: pdf.id, offset: offset))
        for result in [hit(""), hit("a\nb"), hit("目标", UUID(), 0), hit("目标", nil, 1),
                       hit("目标", markdown.id, -1), hit("目标", markdown.id, Int.max)] {
            let target = ReadingSearchTarget(result, in: entry)
            #expect(target == nil)
            let session = ReadingSession(entry: entry, history: saved, target: target)
            #expect(session.source?.id == pdf.id && session.jump.offset == offset)
            #expect(session.searchTask == nil)
        }
    }

    @Test func clippingWinsOverPendingSearch() async throws {
        let entry = sample()
        let page = ReadingPage(entry: entry, sourceID: nil)
        let range = (page.text as NSString).range(of: "正文")
        let item = try ClippingAnchor.capture(entry: entry, page: page, selection: range)
        let clipping = try ClippingTarget(item, in: [Shelf(library: entry.library, mode: entry.mode)])
        let target = try #require(ReadingSearchTarget(hit("目标", markdown.id, 4), in: entry))
        let session = ReadingSession(entry: entry, history: history(), target: target)
        let pending = session.searchTask
        session.reveal(clipping)
        session.fromList(nil)
        await pending?.value
        #expect(session.source == nil)
        #expect(session.match == nil && session.visibleTarget == range && session.jump.match == range)
    }
}
