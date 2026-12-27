import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("本机摘录式回答与范围核对")
struct LibraryAnswerTests {
    private let prompt = "备份周期是多少？"

    private func shelf(_ docs: [Document], using old: Shelf? = nil, revision: UUID? = nil) -> Shelf {
        let library = Library(id: old?.id ?? UUID(), name: "测试库", revision: revision ?? old?.library.revision ?? UUID(),
                              root: old?.library.root ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                              documents: docs)
        return Shelf(library: library, mode: .local)
    }

    private func scope(_ shelves: Shelf...) -> SemanticSelection {
        SemanticSelection(shelves: shelves, state: .init(), scope: .all)
    }

    @Test func noCoverageIsDifferentFromInsufficientEvidence() throws {
        let question = try LibraryQuestion(prompt)
        let empty = try LibraryAnswer(question, selection: scope(shelf([])))
        #expect(empty.state == .emptyScope && empty.quotations.isEmpty)
        let file = Source(name: "说明.pdf", digest: "invalid", segments: [.init(locator: "页", text: "备份周期为一天。")])
        let item = shelf([Document(title: "空白页", body: "", sources: [file])])
        let none = try LibraryAnswer(question, selection: scope(item))
        #expect(none.state == .noPassages && none.coverage.unavailable == 1)
        let unrelated = shelf([Document(title: "文档", body: "服务器配置要点。")])
        let weak = try LibraryAnswer(question, selection: scope(unrelated, item))
        #expect(weak.state == .insufficient && weak.coverage.partial && weak.quotations.isEmpty)
        #expect(AnswerText.status(weak.state) != AnswerText.status(none.state))
        #expect(AnswerText.summary(weak.coverage).contains("不可用"))
    }

    @Test func conflictingSourcesRemainSeparateVerbatimAndLocatable() throws {
        let original = "备份周期为十四天。"
        let file = Source(name: "说明.pdf", digest: LibraryFormat.sha(Data(original.utf8)),
                          segments: [.init(locator: "第 11 页", text: original)])
        let note = Document(title: "说明", body: "## 当前办法\n\n备份周期为七天。", sources: [file])
        let selection = scope(shelf([note]))
        let answer = try LibraryAnswer(LibraryQuestion(prompt), selection: selection)
        #expect(answer.state == .quotations && !answer.coverage.partial)
        #expect(Set(answer.quotations.map(\.text)) == [original, "备份周期为七天。"])
        for quote in answer.quotations {
            let (entry, current) = try answer.current(quote.id, selection: selection, checked: nil)
            #expect(current == quote && entry.doc.id == note.id)
            let citation = AnswerText.citation(quote)
            #expect(citation.contains("测试库") && !citation.contains(entry.library.root.path))
            if quote.origin.sourceID == nil {
                #expect(citation.contains("当前办法") && citation.contains(AnswerText.note))
            } else {
                #expect(citation.contains("第 11 页") && citation.contains(file.name))
            }
        }
    }

    @Test func sameDocumentIDsAcrossLibrariesCannotBypassSelection() throws {
        let doc = Document(title: "同名", body: "备份周期为三天。")
        let first = shelf([doc])
        let hidden = shelf([Document(id: doc.id, title: doc.title, body: "备份周期为九天。")])
        let selected: Set<EntryKey> = [.init(library: first.id, document: doc.id)]
        let both = scope(first, hidden)
        let answer = try LibraryAnswer(LibraryQuestion(prompt), selection: both, checked: selected)
        #expect(answer.coverage.eligible == 1 && answer.quotations.map(\.text) == [doc.body])
        let id = try #require(answer.quotations.first?.id)
        #expect(throws: Problem.self) { try answer.current(id, selection: both, checked: nil) }
        #expect(throws: Problem.self) { try answer.current(id, selection: scope(hidden), checked: selected) }
        let stranger = try LibraryAnswer(LibraryQuestion(prompt), selection: scope(hidden))
        let other = try #require(stranger.quotations.first?.id)
        #expect(throws: Problem.self) { try answer.current(other, selection: both, checked: selected) }
    }

    @Test func changedBodyRevisionOrAccessCannotReuseSameOffset() throws {
        let doc = Document(title: "同名", body: "备份周期为三天。")
        let item = shelf([doc])
        let answer = try LibraryAnswer(LibraryQuestion(prompt), selection: scope(item))
        let id = try #require(answer.quotations.first?.id)
        var changed = doc
        changed.body = "备份周期为六天。"
        let variants = [shelf([changed], using: item), shelf([doc], using: item, revision: UUID()),
                        Shelf(library: item.library, mode: .editor)]
        for variant in variants {
            #expect(throws: Problem.self) { try answer.current(id, selection: scope(variant), checked: nil) }
        }
    }

    @Test func sameOriginalNameAndTextButDifferentDigest() throws {
        let original = Source(name: "说明.pdf", digest: LibraryFormat.sha(Data()),
                              segments: [.init(locator: "第 1 页", text: "备份周期为五天。")])
        var doc = Document(title: "记录", body: "", sources: [original])
        let initial = shelf([doc])
        let answer = try LibraryAnswer(LibraryQuestion(prompt), selection: scope(initial))
        let id = try #require(answer.quotations.first?.id)
        doc.sources = [Source(id: original.id, name: original.name, digest: LibraryFormat.sha(Data([1])),
                              segments: original.segments)]
        let changed = scope(shelf([doc], using: initial))
        #expect(throws: Problem.self) { try answer.current(id, selection: changed, checked: nil) }
    }

    @Test func omittedAndTruncatedNoticesCanCoexist() {
        let coverage = EvidenceCorpus.Coverage(eligible: 10, inspected: 8, unavailable: 1, truncated: true)
        let text = AnswerText.summary(coverage)
        #expect(text.contains("8 篇") && text.contains("2 篇") && text.contains("1 处"))
        #expect(text.contains(AnswerText.truncated))
    }
}
