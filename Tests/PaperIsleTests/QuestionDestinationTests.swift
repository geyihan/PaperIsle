import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("问答回到原文")
struct QuestionDestinationTests {
    private func settle(_ session: QuestionPanelSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.busy {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func prepare(_ model: Workspace, _ entry: Entry) async throws -> (QuestionPanelSession, EvidencePassage) {
        let session = QuestionPanelSession()
        model.checked = [entry.id]
        model.showLibraryQuestion()
        session.edit("当前")
        session.ask(model)
        try await settle(session)
        return (session, try #require(session.answer?.quotations.first))
    }

    @Test func openCheckedNoteAtRenderedOffset() async throws {
        try await CitationFixture.run { model, _, entry in
            let (session, quote) = try await prepare(model, entry)
            let before = model.query
            session.open(quote.id, in: model)
            try await settle(session)
            let target = try #require(model.clippingTarget)
            #expect(model.panel == nil && model.current == entry.id && !model.browsing)
            #expect(model.query == before && session.text.isEmpty && session.answer == nil)
            #expect(target.revision == ReadingRevision(entry) && target.sourceID == nil)
            let reader = ReadingSession(entry: entry, history: model.readingHistory)
            reader.reveal(target)
            #expect(reader.visibleTarget == quote.range)
            #expect((reader.page.text as NSString).substring(with: target.range) == quote.text)
        }
    }

    @Test func externalChangeCannotRedirectOrRestoreOldText() async throws {
        try await CitationFixture.run { model, _, entry in
            let (session, quote) = try await prepare(model, entry)
            let before = model.current
            var changed = entry.doc
            changed.body = "外部修改"
            let external = try LibraryStore.save(changed, in: entry.library)
            session.open(quote.id, in: model)
            try await settle(session)
            #expect(session.answer == nil && session.issue == QuestionPolicy.stale.message)
            #expect(model.current == before && model.panel != nil && model.clippingTarget == nil)
            #expect(try LibraryStore.load(at: external.root).revision == external.revision)
        }
    }

    @Test func unsavedBackgroundEditorCannotBeReplaced() async throws {
        try await CitationFixture.run { model, _, entry in
            model.openEditor(entry.library, entry.doc, [], opening: .background)
            let tab = try #require(model.editor(for: entry.id))
            defer { model.releaseEditor(tab) }
            model.activateEditor(nil)
            tab.input.body = "未保存的输入"
            let (session, quote) = try await prepare(model, entry)
            session.open(quote.id, in: model)
            try await settle(session)
            #expect(session.issue == QuestionUI.cannotOpen && model.clippingTarget == nil)
            #expect(tab.input.body == "未保存的输入" && model.activeEditorID == nil)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test func cancellationAndLateScopeChangesDoNotNavigate() async throws {
        try await CitationFixture.run { model, other, entry in
            let (session, quote) = try await prepare(model, entry)
            let before = model.current
            session.open(quote.id, in: model)
            session.edit("其他笔记")
            await Task.yield()
            #expect(session.answer == nil && !session.busy && model.clippingTarget == nil)
            session.edit("当前")
            session.ask(model)
            try await settle(session)
            try #require(session.answer != nil)
            session.open(quote.id, in: model)
            model.checked = [other.id]
            try await settle(session)
            #expect(session.issue == QuestionPolicy.stale.message)
            #expect(model.clippingTarget == nil && model.current == before && model.checked == [other.id])
        }
    }

    @Test func repeatedTextAndIdenticalNamesUseExactDocumentAndOffset() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let original = home.appending(path: "同名.txt")
        let line = "备份周期为两周。"
        try Data((line + line).utf8).write(to: original)
        let fresh = try LibraryStore.create(at: home.appending(path: "library"), name: "样例")
        let other = Document(title: "同名", body: line)
        let initial = try LibraryStore.save(other, in: fresh)
        let library = try LibraryStore.importFiles([ImportFile(url: original)], into: initial)
        let doc = try #require(library.documents.first(where: { $0.id != other.id }))
        let file = try #require(doc.sources.first)
        let shelf = Shelf(library: library, mode: .readOnly)
        let selection = SemanticSelection(shelves: [shelf], state: .init(), scope: .all)
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        let checked: Set<EntryKey> = [entry.id]
        let answer = try LibraryAnswer(LibraryQuestion("备份周期是多少？"), selection: selection, checked: checked)
        let quote = try #require(answer.quotations.first)
        let target = try QuestionDestination.resolve(quote.id, answer: answer, selection: selection, checked: checked)
        #expect(target.revision == ReadingRevision(entry) && target.sourceID == file.id)
        let page = ReadingPage(entry: entry, sourceID: target.sourceID)
        #expect(target.range == (page.text as NSString).range(of: line))
        let removed = SemanticSelection(shelves: [], state: .init(), scope: .all)
        #expect(throws: Problem.self) {
            try QuestionDestination.resolve(quote.id, answer: answer, selection: removed, checked: checked)
        }
        let url = try LibraryStore.sourceURL(file, in: library)
        try Data("被替换的原件".utf8).write(to: url, options: .atomic)
        #expect(throws: Problem.self) {
            try QuestionDestination.resolve(quote.id, answer: answer, selection: selection, checked: checked)
        }
    }
}
