import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ReadingTests {
    private let markdown = Source(name: "手记.md", digest: "test", segments: [
        Segment(locator: "第 1 行", text: "# 方法"),
        Segment(locator: "第 4 行", text: "~~~swift"),
        Segment(locator: "第 5 行", text: "## 代码里的标题"),
        Segment(locator: "第 6 行", text: "~~~"),
        Segment(locator: "第 7 行", text: "## **第二节**"),
        Segment(locator: "第 9 行", text: "后半段内容")
    ])
    private let pdf = Source(name: "参考.pdf", digest: "fixture", segments: [
        Segment(locator: "第 2 页", text: "摘要第一部分"),
        Segment(locator: "第 5 页", text: "附录内容")
    ])
    private func sample(_ sources: [Source], body: String = "", mode: AccessMode = .local) -> Entry {
        let doc = Document(title: "纸屿阅读测试", body: body, sources: sources)
        let lib = Library(id: UUID(), name: "本机", revision: UUID(), root: Desktop.myLibrary, documents: [doc])
        return Entry(library: lib, mode: mode, doc: doc)
    }

    @Test func markdownOutlineExcludesCodeAndPreservesLines() throws {
        let entry = sample([markdown])
        let page = ReadingPage(entry: entry, sourceID: markdown.id)
        #expect(ReadingPage.initialSource(entry, mark: nil, query: "") == markdown.id)
        #expect(page.outline.map(\.label) == ["方法", "第二节"])
        #expect(page.outline.map(\.depth) == [1, 2])
        #expect(page.text.contains("## 代码里的标题"))
        #expect(!page.text.contains("~~~"))
        let section = try #require(page.outline.last)
        #expect(page.location(at: section.id) == "第 7 行")
        #expect(page.location(at: page.end) == "第 9 行")
        #expect(page.text.contains("后半段内容"))
    }

    @Test func sourceNavigationAndReadOnlyActions() throws {
        let entry = sample([markdown, pdf], mode: .readOnly)
        #expect(ReadingPage.initialSource(entry, mark: nil, query: "") == nil)
        #expect(ReadingPage.initialSource(entry, mark: nil, query: "附录") == pdf.id)
        let page = ReadingPage(entry: entry, sourceID: nil)
        let actions = page.runs.compactMap(\.link)
        #expect(actions.contains(.original(pdf.id)))
        #expect(actions.contains(.excerpt(markdown.id, "第 1 行")))
        #expect(!actions.contains(.edit) && !actions.contains(.summary))
        let original = ReadingPage(entry: entry, sourceID: pdf.id)
        #expect(original.outline.map(\.label) == ["第 2 页", "第 5 页"])
        let match = try #require(ReadingMatches.find("附录", in: original.text).ranges.first)
        #expect(original.location(at: match.location) == "第 5 页")
        #expect(ReadingPage(entry: entry, sourceID: UUID()).sourceID == nil)
    }

    @Test func longPlainTextAndHeadingRules() {
        let segments = (1...Policy.maxSegments).map { Segment(locator: "第 \($0) 行", text: "固定行与中文字符 \($0)") }
        let src = Source(name: "正文.txt", digest: "text", segments: segments)
        let entry = sample([src])
        let page = ReadingPage(entry: entry, sourceID: src.id)
        #expect(page.locations.count == Policy.maxSegments)
        #expect(page.location(at: page.end) == segments.last?.locator)
        #expect(page.outline.count == Policy.maxSegments / ReadingPolicy.outlineInterval)
        #expect(Paragraph.heading("####### 超长标题") == nil)
        #expect(Paragraph.heading("# ") == nil)
        #expect(Paragraph.heading("#无空格") == nil)
        #expect(Paragraph.parse("## 第一节\n~~~\n## 代码\n~~~\n### 第二节").map(\.level) == [2, 0, 3])
    }

    @Test func rangesRespectUnicodeAndCycle() throws {
        let text = "𠀀 e\u{301} / Alpha / 中文 / ALPHA / 中文"
        let hits = ReadingMatches.find(" alpha ", in: text)
        #expect(hits.ranges.count == 2)
        #expect(hits.ranges.map { (text as NSString).substring(with: $0) } == ["Alpha", "ALPHA"])
        #expect(hits.next(from: 1, backward: false) == 0)
        #expect(hits.next(from: 0, backward: true) == 1)
        #expect(ReadingMatches.find("中文", in: text).ranges.count == 2)
        #expect(ReadingMatches.find("空", in: text).next(from: 0, backward: false) == 0)
    }

    @Test func ignoresToolbarAndMetadataInTextSearch() {
        let page = ReadingPage(entry: sample([], body: "用于检索的正文"), sourceID: nil)
        #expect(ReadingMatches.find("正文", in: page.text, scope: page.searchable).ranges.count == 1)
        #expect(ReadingMatches.find("补充资料", in: page.text, scope: page.searchable).ranges.isEmpty)
        #expect(ReadingMatches.find("更新于", in: page.text, scope: page.searchable).ranges.isEmpty)
        let invalid = NSRange(location: Int.max, length: Int.max)
        #expect(ReadingMatches.find("正文", in: page.text, scope: invalid).ranges.isEmpty)
    }

    @Test func rejectsBadQueriesAndLimitsHighlights() {
        let tooLong = String(repeating: "字", count: Policy.maxQuery + 1)
        for q in ["", "   ", "a\nb", tooLong, "a" + String(repeating: "\u{301}", count: ReadingPolicy.maxQueryBytes)] {
            #expect(ReadingMatches.find(q, in: q).ranges.isEmpty)
        }
        let result = ReadingMatches.find("字", in: String(repeating: "字", count: ReadingPolicy.matchLimit + 1))
        #expect(result.truncated && result.ranges.count == ReadingPolicy.matchLimit)
    }

    @Test func historySeparatesLibrariesAndIgnoresChangedDocuments() {
        var record = ReadingRecord()
        let first = sample([markdown])
        let copy = Entry(library: sample([]).library, mode: .readOnly, doc: first.doc)
        let mark = ReadingMark(key: first.id, modified: first.doc.modified, source: markdown.id, offset: 48)
        record.put(mark)
        #expect(record.lookup(first) == mark)
        #expect(record.lookup(copy) == nil)
        var changed = first.doc
        changed.modified.addTimeInterval(1)
        #expect(record.lookup(Entry(library: first.library, mode: first.mode, doc: changed)) == nil)
        record.put(.init(key: first.id, modified: first.doc.modified, source: UUID(), offset: 99))
        #expect(record.lookup(first) == nil)
        for _ in 0...ReadingPolicy.historyLimit {
            record.put(.init(key: sample([]).id, modified: first.doc.modified, source: nil, offset: 1))
        }
        #expect(record.marks.count == ReadingPolicy.historyLimit)
        #expect(!record.marks.contains { $0.key == first.id })
    }

    @MainActor @Test func persistedSessionAndInvalidHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: ReadingPolicy.historyName)
        let entry = sample([markdown, pdf])
        let history = ReadingHistory(file: file)
        let session = ReadingSession(entry: entry, history: history, query: "")
        session.open(markdown.id)
        let section = try #require(session.page.outline.last)
        session.scrolled(to: section.id, progress: 0.5)
        session.open(nil)
        session.open(markdown.id)
        #expect(session.jump.offset == section.id)
        session.scrolled(to: section.id, progress: 0.5)
        history.flush()
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(markdown.name))
        let restored = ReadingSession(entry: entry, history: ReadingHistory(file: file), query: "")
        #expect(restored.source?.id == markdown.id)
        #expect(restored.jump.offset == section.id)
        let invalid = ReadingRecord(marks: [.init(key: entry.id, modified: entry.doc.modified, source: nil, offset: -1)])
        let corrupted = try JSONEncoder().encode(invalid)
        try corrupted.write(to: file)
        #expect(throws: Problem.self) { try ReadingRecord.read(file) }
        let protected = ReadingHistory(file: file)
        protected.remember(.init(key: entry.id, modified: entry.doc.modified, source: nil, offset: 3))
        protected.flush()
        #expect(try Data(contentsOf: file) == corrupted)
    }

    @Test func previousSettingsDoNotRequireNewFields() throws {
        let data = Data(#"{"mounts":[],"favorites":[],"examples":true,"serif":false,"size":16}"#.utf8)
        let state = try JSONDecoder().decode(LocalState.self, from: data)
        #expect(state.lastFocus == nil && state.size == .regular)
    }
}
