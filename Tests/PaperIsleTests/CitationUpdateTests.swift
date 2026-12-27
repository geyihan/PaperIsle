import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("逐条引文更新预览")
struct CitationUpdateTests {
    private struct Fixture {
        let id = UUID(), revision = UUID()
        var article = Document(title: "原稿", body: "新段落🌲\n[链接](file:///tmp/test) & <b>\n第三段")
        var note = Document(title: "专题", body: "")

        init(newline: String = "\n", duplicate: Bool = false) {
            let key = EntryKey(library: id, document: article.id)
            let citations = (1...3).map { number in
                "〔\(duplicate ? 1 : number)〕 文档 1 · 原稿 · 笔记正文 · 第 \(number) 行 · [在纸屿中打开](\(key.link))\n\n> 旧\(number)"
            }
            note.body = (["## 专题要点", "- 结论 e\u{301} 〔1〕〔2〕", "## 原文引用"] + citations + ["**批注**　不更改🌲"])
                .joined(separator: "\n\n").replacingOccurrences(of: "\n", with: newline)
        }

        func selection(mode: AccessMode = .local, version: UUID? = nil) -> SemanticSelection {
            let library = Library(id: id, name: "测试", revision: version ?? revision,
                                  root: FileManager.default.temporaryDirectory, documents: [article, note])
            return SemanticSelection(shelves: [.init(library: library, mode: mode)], state: .init(), scope: .all)
        }

        func results() throws -> [CitationFinding] {
            let index = try CitationIndex(selection: selection(), checked: [EntryKey(library: id, document: note.id)])
            let findings = try CitationReview.run(index)
            try #require(findings.count == 3)
            return findings
        }
    }

    @Test func sortedRangesKeepUnselectedParagraphsAndBytes() throws {
        for newline in ["\n", "\r\n", "\r"] {
            let fixture = Fixture(newline: newline)
            let results = try fixture.results()
            let preview = try CitationUpdate(chosen: [results[2], results[0]], selection: fixture.selection())
            let expected = fixture.note.body.replacingOccurrences(of: "> 旧1", with: "> 新段落🌲")
                .replacingOccurrences(of: "> 旧3", with: "> 第三段")
            #expect(preview.body.utf8.elementsEqual(expected.utf8))
            #expect(preview.changes.map(\.before) == ["> 旧1", "> 旧3"])
            for change in preview.changes {
                #expect((preview.body as NSString).substring(with: change.updatedRange) == change.after)
            }
            #expect(preview.note.entry.doc.body == fixture.note.body)
        }
    }

    @Test func replacementUsesLiteralWriterOnly() throws {
        let fixture = Fixture()
        let item = try fixture.results()[1]
        let preview = try CitationUpdate(chosen: [item], selection: fixture.selection())
        let change = try #require(preview.changes.first)
        #expect(change.after.contains("&amp; &lt;b&gt;"))
        #expect(!change.after.contains("file://"))
        #expect(!change.after.contains("]("))
        #expect(preview.body.contains("**批注**　不更改🌲"))
    }

    @Test func refusesStaleSnapshotsAndLostAccess() throws {
        let original = Fixture()
        let chosen = try original.results()
        var changed = original
        changed.article.body += "\n额外一行"
        var moved = original
        moved.note.body = moved.note.body.replacingOccurrences(of: "不更改", with: "已变动")
        for selection in [changed.selection(), moved.selection(), original.selection(mode: .readOnly),
                          original.selection(version: UUID())] {
            #expect(throws: Problem.self) { try CitationUpdate(chosen: chosen, selection: selection) }
        }
    }

    @Test func rejectsDuplicateMixedAndUnavailableSelections() throws {
        let fixture = Fixture(), duplicate = Fixture(duplicate: true)
        let pick = try fixture.results()[0], other = try duplicate.results()[0]
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [], selection: fixture.selection()) }
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [pick, pick], selection: fixture.selection()) }
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [pick, other], selection: fixture.selection()) }
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [other], selection: duplicate.selection()) }
        var repeated = fixture
        repeated.article.body += "\n新段落🌲"
        let invalid = try repeated.results()[0]
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [invalid], selection: repeated.selection()) }
    }

    @Test func scopeChangeCannotReadAnExcludedSource() throws {
        var fixture = Fixture()
        fixture.note.tags = ["核对"]
        let chosen = try fixture.results()
        let filtered = SemanticSelection(shelves: fixture.selection().shelves, state: .init(), scope: .all,
                                         filter: .init(tag: "核对"))
        #expect(throws: Problem.self) { try CitationUpdate(chosen: chosen, selection: filtered) }
    }

    @Test func independentSourcesRequireEverySelectedPairToRemainCurrent() throws {
        let id = UUID(), revision = UUID()
        let articles = [Document(title: "原稿", body: "甲"), Document(title: "原稿", body: "乙")]
        let paragraphs = articles.enumerated().map { i, article in
            let key = EntryKey(library: id, document: article.id)
            return "〔\(i + 1)〕 文档 \(i + 1) · 原稿 · 笔记正文 · 第 1 行 · [在纸屿中打开](\(key.link))\n\n> 旧段落"
        }
        let note = Document(title: "专题", body: paragraphs.joined(separator: "\n\n"))
        func selection(_ sources: [Document]) -> SemanticSelection {
            let library = Library(id: id, name: "资料", revision: revision, root: FileManager.default.temporaryDirectory,
                                  documents: [note] + sources)
            return SemanticSelection(shelves: [.init(library: library, mode: .editor)], state: .init(), scope: .all)
        }
        let original = selection(articles)
        let found = try CitationReview.run(CitationIndex(selection: original))
        try #require(found.count == 2)
        let preview = try CitationUpdate(chosen: found, selection: original)
        #expect(preview.changes.map(\.after) == ["> 甲", "> 乙"])
        var changed = articles
        changed[1].body = "再次改动"
        #expect(throws: Problem.self) { try CitationUpdate(chosen: found, selection: selection(changed)) }
        let one = try CitationUpdate(chosen: [found[0]], selection: selection(changed))
        #expect(one.body.hasSuffix(paragraphs[1]))
    }

    @Test func overlongResultOrCancellationCannotProduceDraft() async throws {
        var value = Fixture()
        value.note.body += String(repeating: "文", count: Policy.maxNote - value.note.body.count)
        let fixture = value
        let chosen = try fixture.results()
        #expect(throws: Problem.self) { try CitationUpdate(chosen: chosen, selection: fixture.selection()) }
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CitationUpdate(chosen: chosen, selection: fixture.selection())
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }
}

struct OrdinaryUpdateTests {
    private func setup(_ body: String = "## 新章节\n\n服务监听 9080 端口", writable: Bool = true,
                       library: String = "运维 · 东区") throws -> (SemanticSelection, CitationFinding) {
        let doc = Document(title: "部署", body: body)
        let base = Library(id: UUID(), name: library, revision: UUID(), root: FileManager.default.temporaryDirectory,
                           documents: [doc])
        let source = Entry(library: base, mode: .local, doc: doc)
        let clip = Clipping(id: UUID(), key: source.id, sourceID: nil, documentTitle: doc.title,
                            libraryName: library, sourceName: nil, locator: "旧章节", quote: "8080",
                            note: "不改批注", offset: 0, created: Date(), modified: doc.modified)
        let md = try ClippingMarkdown.render([clip], includeNotes: true).replacingOccurrences(of: "\n", with: "\r\n")
        let note = Document(title: "摘录", body: md)
        let owner = Library(id: UUID(), name: "摘录库", revision: UUID(), root: base.root, documents: [note])
        let scope = SemanticSelection(shelves: [Shelf(library: base, mode: .local),
                                                Shelf(library: owner, mode: writable ? .editor : .readOnly)],
                                      state: .init(), scope: .all)
        let result = try CitationReview.run(CitationIndex(selection: scope))
        return (scope, try #require(result.first))
    }

    @Test func verifiesTextAndLocatorWithEscapedSeparator() throws {
        let (scope, item) = try setup()
        #expect(item.canSelectPassage && !item.canPropose)
        var engine = OrdinaryCitationReview()
        let next = try engine.propose(item, text: "9080", confirmedBody: true)
        let result = try CitationUpdate(chosen: [next], selection: scope)
        let expected = item.link.note.entry.doc.body.replacingOccurrences(of: "8080", with: "9080")
            .replacingOccurrences(of: "旧章节", with: "新章节")
        #expect(result.body.utf8.elementsEqual(expected.utf8))
        #expect(result.body.contains("不改批注"))
        #expect(throws: Problem.self) { try engine.propose(item, text: "不可验证的内容", confirmedBody: true) }
    }

    @Test func loneLabelRequiresExplicitBodyChoiceAgainAtPreview() throws {
        let (scope, item) = try setup()
        var engine = OrdinaryCitationReview()
        #expect(item.requiresBodyConfirmation)
        #expect(throws: Problem.self) { try engine.propose(item, text: "9080") }
        let valid = try engine.propose(item, text: "9080", confirmedBody: true)
        let unconfirmed = CitationFinding(valid.link, valid.state, valid.passage)
        #expect(throws: Problem.self) { try CitationUpdate(chosen: [unconfirmed], selection: scope) }
    }

    @Test func refusesDuplicateAndReadOnlyAndTruncated() throws {
        var engine = OrdinaryCitationReview()
        let (_, duplicate) = try setup("## 新章节\n\n9080 与 9080")
        #expect(throws: Problem.self) { try engine.propose(duplicate, text: "9080", confirmedBody: true) }
        let (_, locked) = try setup(writable: false)
        #expect(throws: Problem.self) { try engine.propose(locked, text: "9080", confirmedBody: true) }
        let (_, incomplete) = try setup("## 新章节\n\n9080...")
        #expect(throws: Problem.self) { try engine.propose(incomplete, text: "9080...", confirmedBody: true) }
    }

    @Test func removedHeadingAndMultipleSeparatorsRoundTrip() throws {
        let (scope, item) = try setup("新内容", library: "资料 · · 编辑")
        var review = OrdinaryCitationReview()
        let change = try review.propose(item, text: "新内容", confirmedBody: true)
        let updated = try CitationUpdate(chosen: [change], selection: scope)
        #expect(!updated.body.contains("旧章节"))
        let parsed = try #require(try CitationScanner.scan(updated.body).first)
        #expect(parsed.kind == .clipping(library: "资料 · · 编辑", labels: []))
    }

    @Test func positionOnlyChangesNoQuoteBytes() throws {
        let (scope, item) = try setup("## 新章节\n\n服务监听 8080 端口")
        var review = OrdinaryCitationReview()
        let change = try review.propose(item, text: "8080", confirmedBody: true)
        let updated = try CitationUpdate(chosen: [change], selection: scope)
        #expect(updated.changes.first?.before == updated.changes.first?.after)
        #expect(updated.body.contains("新章节"))
    }
}
