import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("引文与当前原文核对")
struct CitationReviewTests {
    private func file(_ rows: [(String, String)], name: String = "原件.pdf") -> Source {
        Source(name: name, digest: "demo", segments: rows.map { Segment(locator: $0.0, text: $0.1) })
    }

    private func review(_ body: String, sources: [Source] = [], quote: String = "原文",
                        label: String = "〔1〕 文档 1 · 标题 · 笔记正文 · 第 2 行",
                        mode: AccessMode = .local) throws -> CitationFinding {
        let original = Document(title: "标题", body: body, sources: sources)
        let id = UUID(), key = EntryKey(library: id, document: original.id)
        let note = Document(title: "摘录", body: "\(label) · [在纸屿中打开](\(key.link))\n\n> \(ClippingMarkdown.literal(quote))")
        let library = Library(id: id, name: "测试", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [original, note])
        let selection = SemanticSelection(shelves: [.init(library: library, mode: mode)], state: .init(), scope: .all)
        let index = try CitationIndex(selection: selection, checked: [EntryKey(library: id, document: note.id)])
        let result = try #require(try CitationReview.run(index).first)
        let single = try CitationReview.inspect(result.link)
        #expect(single.state == result.state && single.passage == result.passage)
        return result
    }

    @Test func exactMovedAmbiguousChangedAndMissing() throws {
        #expect(try review("\r\n原文").state == .matched)
        let moved = try review("\n新内容\n\n原文")
        #expect(moved.state == .moved && moved.passage?.position == 3)
        #expect(!moved.canPropose)
        #expect(try review("原文\n原文").state == .ambiguous)
        #expect(try review("新内容\n新内容").state == .ambiguous)
        #expect(try review("其他").state == .missing)
        let changed = try review("\n新内容")
        #expect(changed.state == .possibleChange && changed.canPropose)
        #expect(changed.passage?.text == "新内容" && changed.passage?.locator == "第 2 行")
        #expect(try !review("\n新内容", mode: .readOnly).canPropose)
        #expect(try review("\n新内容", label: "〔1〕 文档 1 · 旧标题 · 笔记正文 · 第 2 行").state == .unavailable)
    }

    @Test func sourceSegmentsCannotFallBackToNoteOrOtherFiles() throws {
        let label = "〔1〕 文档 1 · 标题 · 原件.pdf · 第 7 页"
        let source = file([("第 7 页", "现在的文字")])
        let result = try review("原文", sources: [source], label: label)
        #expect(result.state == .possibleChange)
        #expect(result.passage?.sourceID == source.id && result.passage?.position == 0)
        #expect(try review("原文", label: label).state == .missing)
        #expect(try review("原文", sources: [file([("第 7 页", "原文")], name: "其他.pdf")], label: label).state == .missing)
        #expect(try review("", sources: [file([("第 9 页", "原文")])], label: label).state == .moved)
        let repeated = file([("第 7 页", "第一段"), ("第 7 页", "第二段")])
        #expect(try review("", sources: [repeated], label: label).state == .ambiguous)
        #expect(try review("", sources: [repeated, source], label: label).state == .ambiguous)
        #expect(try review("", sources: [source, source], label: label).state == .ambiguous)
    }

    @Test func incompleteOrUnboundedEvidenceCannotPropose() throws {
        let long = String(repeating: "段", count: Policy.excerptLength + 1)
        #expect(try review("\n" + long).state == .incomplete)
        #expect(try review("\n原文", quote: "原文…").state == .incomplete)
        #expect(try review("\n原文", quote: "原文...").state == .incomplete)
        let label = "〔1〕 文档 1 · 标题 · 原件.pdf · 第 7 页"
        #expect(try review("", sources: [file([("第 7 页", "跨\n行")])], label: label).state == .incomplete)
        let oversized = file([("第 7 页", String(repeating: "x", count: Policy.maxRecord + 1))])
        #expect(try review("", sources: [oversized], label: label).state == .limited)
    }

    @Test func readingTextExcludesActionsTitlesAndGeneratedLabels() throws {
        #expect(try review("**原文**", label: "测试库").state == .matched)
        #expect(try review("其他", quote: "标题", label: "测试库").state == .missing)
        #expect(try review("其他", quote: "补充资料", label: "测试库").state == .missing)
        #expect(try review("原文原文", label: "测试库").state == .ambiguous)
        #expect(try review("aaa", quote: "aa", label: "测试库").state == .ambiguous)
        let source = file([("第 7 页", "段落")])
        let label = "测试库 · 原件.pdf · 第 7 页"
        #expect(try review("原文", sources: [source], quote: "第 7 页", label: label).state == .missing)
        #expect(try review("原文", sources: [source], label: label).state == .missing)
        #expect(try review("原文", sources: [source], quote: "段落", label: label).state == .matched)
        #expect(try review("", sources: [file([("第 9 页", "原文")])], label: label).state == .moved)
        #expect(try review("原文", label: label).state == .missing)
    }

    @Test func failedGroupCannotBecomeALimitOrPolluteOtherOrigins() throws {
        let source = file([("第 1 页", "\0")])
        let article = Document(title: "标题", body: "文字", sources: [source])
        let id = UUID(), key = EntryKey(library: id, document: article.id)
        let citations = ["原件.pdf · 第 1 页", "笔记正文 · 第 1 行", "原件.pdf · 第 1 页"]
        let body = citations.enumerated().map { index, hint in
            "〔\(index + 1)〕 文档 1 · 标题 · \(hint) · [在纸屿中打开](\(key.link))\n\n> 文字"
        }.joined(separator: "\n\n")
        let note = Document(title: "核对", body: body)
        let library = Library(id: id, name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [note, article])
        let selection = SemanticSelection(shelves: [.init(library: library, mode: .local)], state: .init(), scope: .all)
        let index = try CitationIndex(selection: selection, checked: [EntryKey(library: id, document: note.id)])
        let results = try CitationReview.run(index)
        #expect(results.map(\.state) == [.unavailable, .matched, .unavailable])
        #expect(try review("\n新内容", quote: "原文…  ").state == .incomplete)
        #expect(try review("# 新章节\n\n原文", label: "资料 · 原件.pdf").state == .unavailable)
    }

    @Test func unavailableAndCancelledSourcesDoNotReturnProposals() async throws {
        let id = UUID()
        let key = EntryKey(library: UUID(), document: UUID())
        let note = Document(title: "引用", body: "资料 · [在纸屿中打开](\(key.link))\n\n> 内容")
        let library = Library(id: id, name: "测试", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [note])
        let selection = SemanticSelection(shelves: [.init(library: library, mode: .local)], state: .init(), scope: .all)
        let index = try CitationIndex(selection: selection)
        let review = try CitationReview.run(index)
        #expect(review.first?.state == .unavailable)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CitationReview.run(index)
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}
