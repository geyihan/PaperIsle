import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("问答权限、存储和阅读集成")
struct QuestionIntegrationTests {
    private func settle(_ session: QuestionPanelSession, _ model: Workspace) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while session.busy || model.busySearching || model.inProgress || model.recognition.loading {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func answerAcrossNoteAndOriginalThenRevealOnlyTheOriginal() async throws {
        try await CitationFixture.run { model, _, source in
            let file = model.files.home.appending(path: "周期说明.txt")
            let original = "备份周期为两周。"
            try Data(original.utf8).write(to: file)
            var note = source.doc
            note.body = "备份周期为一周。"
            let saved = try LibraryStore.save(note, in: source.library)
            let imported = try LibraryStore.importFiles([ImportFile(url: file)], into: saved)
            let attachment = try #require(imported.documents.first { $0.sources.first?.name == file.lastPathComponent })
            let targetKey = EntryKey(library: imported.id, document: attachment.id)
            let session = QuestionPanelSession()
            model.refresh()
            try await settle(session, model)
            let entry = try #require(model.materialEntry(targetKey))
            model.checked = [source.id, targetKey]
            model.showLibraryQuestion()
            session.edit("备份周期是多少？")
            session.ask(model)
            try await settle(session, model)
            let answer = try #require(session.answer)
            #expect(answer.coverage.eligible == 2 && answer.state == .quotations)
            #expect(Set(answer.quotations.map(\.text)) == [note.body, original])
            let quote = try #require(answer.quotations.first(where: { $0.origin.key == targetKey }))
            session.open(quote.id, in: model)
            try await settle(session, model)
            let target = try #require(model.clippingTarget)
            #expect(model.current == targetKey && model.panel == nil && model.editorTabs.isEmpty)
            let reader = ReadingSession(entry: entry, history: model.readingHistory)
            reader.reveal(target)
            #expect(reader.page.sourceID == attachment.sources.first?.id && reader.visibleTarget == quote.range)
            #expect((reader.page.text as NSString).substring(with: target.range) == original)
            #expect(try LibraryStore.load(at: imported.root).revision == imported.revision)
        }
    }

    @Test func accessChangeCancelsOldAnswerButReadOnlyCanAskAgain() async throws {
        try await CitationFixture.run(mounted: true) { model, _, entry in
            let session = QuestionPanelSession()
            model.checked = [entry.id]
            model.showLibraryQuestion()
            session.edit("当前")
            session.ask(model)
            try await settle(session, model)
            let quote = try #require(session.answer?.quotations.first)
            let mount = try #require(model.shelves.first(where: { $0.id == entry.id.library })?.mount)
            try #require(mount.mode == .editor)
            try model.toggleWrite(mount)
            try await settle(session, model)
            session.open(quote.id, in: model)
            #expect(session.issue == QuestionPolicy.stale.message && session.answer == nil)
            #expect(model.clippingTarget == nil && model.editorTabs.isEmpty)
            model.checked = [entry.id]
            session.ask(model)
            try await settle(session, model)
            #expect(session.answer?.quotations.first?.origin.mode == .readOnly)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test func unresolvedExternalChangesHideOldTextAndBlockNewAnswers() async throws {
        try await CitationFixture.run { model, _, entry in
            let session = QuestionPanelSession()
            model.checked = [entry.id]
            model.showLibraryQuestion()
            session.edit("当前")
            session.ask(model)
            try await settle(session, model)
            try #require(session.answer?.state == .quotations)
            model.markdownNotice("临时库待刷新", id: entry.library.id)
            session.invalidateIfNeeded(QuestionPanelStamp(model))
            #expect(session.answer == nil && session.issue == QuestionPolicy.stale.message)
            session.ask(model)
            #expect(!session.busy && session.issue == QuestionPolicy.stale.message)
            #expect(model.clippingTarget == nil && model.drafts?.items.isEmpty == true)
        }
    }

    @Test func unansweredQuestionAndResultsStayOutOfPreferences() async throws {
        try await CitationFixture.run { model, _, entry in
            let session = QuestionPanelSession()
            model.checked = [entry.id]
            model.showLibraryQuestion()
            let before = try Data(contentsOf: model.files.settings)
            let original = model.query
            for text in ["当前", "未收录问题 " + UUID().uuidString] {
                session.edit(text)
                session.ask(model)
                try await settle(session, model)
                #expect(session.answer?.state == (text == "当前" ? .quotations : .insufficient))
            }
            session.close()
            #expect(model.query == original && model.checked == [entry.id])
            #expect(try Data(contentsOf: model.files.settings) == before)
            #expect(model.editorTabs.isEmpty && model.drafts?.items.isEmpty == true)
        }
    }
}
