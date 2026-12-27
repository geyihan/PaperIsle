import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("库内问答范围与原文片段")
struct EvidenceCorpusTests {
    private func shelf(_ docs: [Document], pending: [UUID: String] = [:], folders: [LibraryFolder] = []) -> Shelf {
        let id = UUID()
        let library = Library(id: id, name: "资料", revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: id.uuidString),
                              documents: docs, folders: folders, pendingIdentities: pending)
        return Shelf(library: library, mode: .readOnly)
    }

    private func corpus(_ docs: [Document]) throws -> EvidenceCorpus {
        try EvidenceCorpus(selection: SemanticSelection(shelves: [shelf(docs)], state: .init(), scope: .all))
    }

    @Test func rawReadingOffsetsSurviveMarkupUnicodeAndSourceChanges() throws {
        let source = Source(name: "部署手册.pdf", digest: LibraryFormat.sha(Data("test".utf8)), segments: [
            .init(locator: "第 7 页", text: "当前版本为 0.79.0。需要核对。"),
            .init(locator: "第 8 页", text: "Backup enabled. Next step!")
        ])
        let document = Document(title: "不可作为证据", body: "## 章节\n\n**重要**事项🌲。第二句是“完成。”\n\n另起一段。", sources: [source])
        let item = shelf([document])
        let entry = Entry(library: item.library, mode: item.mode, doc: document)
        let result = try EvidenceCorpus(selection: .init(shelves: [item], state: .init(), scope: .all))
        #expect(result.coverage.inspected == 1 && !result.coverage.partial)
        let lines = result.passages.map(\.text)
        #expect(lines == ["重要事项🌲。", "第二句是“完成。”", "另起一段。", "当前版本为 0.79.0。", "需要核对。", "Backup enabled.", "Next step!"])
        #expect(result.passages.first?.locator == "章节")
        #expect(result.passages.last?.locator == "第 8 页" && result.passages.last?.segment == 1)
        for passage in result.passages {
            let page = ReadingPage(entry: entry, sourceID: passage.origin.sourceID)
            let text = (page.text as NSString).substring(with: passage.range)
            #expect(passage.text.utf8.elementsEqual(text.utf8))
            #expect(passage.origin.mode == .readOnly && passage.origin.key == entry.id)
            let selectable = try #require(ClippingAnchor.Content(entry, page))
            #expect(selectable.permits(passage.range))
        }
    }

    @Test func filtersBeforeReadingAndRejectsStaleCheckmarks() throws {
        let folder = LibraryFolder(name: "指定目录")
        let note = Document(title: "同名", body: "范围内", folderID: folder.id, tags: ["选择"])
        let hidden = Document(title: "同名", body: "另一个目录", tags: ["选择"])
        let filtered = Document(title: "同名", body: "其他标签", folderID: folder.id)
        let item = shelf([note, hidden, filtered], folders: [folder])
        let other = shelf([Document(id: note.id, title: "同名", body: "另一个库")])
        let scope = SemanticSelection(shelves: [item, other], state: .init(), scope: .folder(item.id, folder.id),
                                      filter: .init(tag: "选择"))
        let key = EntryKey(library: item.id, document: note.id)
        #expect(try EvidenceCorpus(selection: scope, checked: [key]).passages.map(\.text) == ["范围内"])
        #expect(try EvidenceCorpus(selection: scope).coverage.eligible == 1)
        for invalid: Set<EntryKey> in [[], [key, .init(library: other.id, document: note.id)],
                                      [.init(library: item.id, document: hidden.id)],
                                      [.init(library: item.id, document: filtered.id)]] {
            #expect(throws: Problem.self) { try EvidenceCorpus(selection: scope, checked: invalid) }
        }
        let repeated = SemanticSelection(shelves: [shelf([note, note])], state: .init(), scope: .all)
        #expect(throws: Problem.self) { try EvidenceCorpus(selection: repeated) }
    }

    @Test func titlesReferenceControlsAndNonTextFilesAreNotAnswers() throws {
        let image = Source(name: "附件.png", digest: LibraryFormat.sha(Data("demo".utf8)), segments: [])
        let empty = Document(title: "提示标题", body: "## 目录标题", sources: [image])
        let result = try corpus([empty])
        #expect(result.passages.isEmpty && result.coverage.unavailable == 1 && result.coverage.partial)
        let file = Source(name: "原件.pdf", digest: LibraryFormat.sha(Data("example".utf8)), segments: [.init(locator: "页眉", text: "有效正文")])
        let body = try corpus([Document(title: "提示标题", body: "", sources: [file])])
        #expect(body.passages.map(\.text) == ["有效正文"])
        #expect(body.passages.first?.origin.sourceID == file.id)
    }

    @Test func forgedSourcesAreUnavailableWithoutSuppressingReadableNotes() throws {
        let files = ["隐藏.sh", ".内部.md", "图像.png", "../越界.pdf"].map {
            Source(name: $0, digest: LibraryFormat.sha(Data("test".utf8)), segments: [.init(locator: "第一页", text: "不应出现在结果中。")])
        }
        let result = try corpus([Document(title: "正文", body: "可以显示。", sources: files)])
        #expect(result.coverage.unavailable == files.count && result.coverage.partial)
        #expect(result.passages.map(\.text) == ["可以显示。"])
    }

    @Test func perDocumentLimitDistinguishesExactFitFromOmission() throws {
        let body = String(repeating: "完整段落。", count: QuestionPolicy.maxPassagesPerDocument)
        let exact = try corpus([Document(title: "刚好", body: body)])
        #expect(exact.passages.count == QuestionPolicy.maxPassagesPerDocument && !exact.coverage.partial)
        let overflow = try corpus([Document(title: "超过", body: body + "未收录。"),
                                   Document(title: "其他", body: "另一篇。")])
        #expect(overflow.coverage.truncated && overflow.coverage.inspected == 2)
        #expect(overflow.passages.count == QuestionPolicy.maxPassagesPerDocument + 1)
        #expect(overflow.passages.contains { $0.text == "另一篇。" })
        #expect(!overflow.passages.contains { $0.text == "未收录。" })
    }

    @Test func hiddenIdentityOversizedSentencesAndRepeatedText() throws {
        let item = Document(title: "不稳定", body: "不能带入")
        let unstable = shelf([item], pending: [item.id: "pending.md"])
        let hidden = try EvidenceCorpus(selection: .init(shelves: [unstable], state: .init(), scope: .all))
        #expect(hidden.passages.isEmpty && hidden.coverage.partial)
        let huge = String(repeating: "文", count: QuestionPolicy.maxText + 1)
        let visible = try corpus([Document(title: "长段落", body: huge + "。完整句。完整句。")])
        #expect(visible.coverage.truncated)
        #expect(visible.passages.map(\.text) == ["完整句。", "完整句。"])
        #expect(Set(visible.passages.map(\.id)).count == 2)
    }

    @Test func documentSelectionPrecedesBudgetAndCancellation() async throws {
        let docs = (0...QuestionPolicy.maxDocuments).map { Document(title: "资料\($0)", body: "有效内容") }
        let item = shelf(docs)
        let selection = SemanticSelection(shelves: [item], state: .init(), scope: .all)
        let full = try EvidenceCorpus(selection: selection)
        #expect(full.coverage.omitted == 1 && full.coverage.partial)
        let key = try #require(docs.first(where: { candidate in
            !full.passages.contains(where: { $0.origin.key.document == candidate.id })
        }))
        let subset = try EvidenceCorpus(selection: selection, checked: [EntryKey(library: item.id, document: key.id)])
        #expect(subset.passages.first?.origin.key.document == key.id && !subset.coverage.partial)
        let all = Set(docs.map { EntryKey(library: item.id, document: $0.id) })
        #expect(throws: Problem.self) { try EvidenceCorpus(selection: selection, checked: all) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EvidenceCorpus(selection: selection)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
