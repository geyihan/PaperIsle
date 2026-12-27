import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("核对结果交给编辑器", .serialized)
struct CitationHandoffTests {
    private func prepare(_ model: Workspace, _ note: Entry) async throws -> CitationPanelSession {
        model.checked = [note.id]
        model.showCitationReview()
        let session = CitationPanelSession()
        session.start(model)
        try await CitationFixture.settle(session, model)
        let first = try #require(session.report?.findings.first)
        session.mark(first.id, included: true, in: model)
        session.prepare(model)
        try await CitationFixture.settle(session, model)
        try #require(session.preview != nil)
        return session
    }

    @Test func opensOnlyAsPendingInputAndStagesLocalDraft() async throws {
        try await CitationFixture.run { model, note, source in
            let session = try await prepare(model, note)
            let body = try #require(session.preview?.body)
            session.confirm(model)
            try await CitationFixture.settle(session, model)
            #expect(session.issue == nil && model.panel == nil)
            let tab = try #require(model.activeEditor)
            #expect(tab.key == note.id && tab.hasEdits && !tab.isReadOnly && !tab.sourceChanged)
            #expect(tab.input.body == body && tab.original.body == note.doc.body)
            try await tab.stageForExit()
            let drafts = try DraftStore.load(home: model.files.home)
            #expect(drafts.items.count == 1 && drafts.items.first?.body == body)
            let disk = try LibraryStore.load(at: note.library.root)
            #expect(disk.revision == note.library.revision)
            #expect(disk.documents.first { $0.id == note.doc.id }?.body == note.doc.body)
            #expect(disk.documents.first { $0.id == source.doc.id }?.body == source.doc.body)
            model.releaseEditor(tab)
        }
    }

    @Test func diskChangeOnEitherSideStopsBeforeOpening() async throws {
        for replaceNote in [true, false] {
            try await CitationFixture.run { model, note, source in
                let session = try await prepare(model, note)
                var changed = replaceNote ? note.doc : source.doc
                changed.body += "\n来自其他窗口的内容"
                let external = try LibraryStore.save(changed, in: note.library)
                session.confirm(model)
                try await CitationFixture.settle(session, model)
                #expect(session.issue == CitationUI.stale && session.preview == nil)
                #expect(model.editorTabs.isEmpty && model.drafts?.items.isEmpty == true)
                #expect(try LibraryStore.load(at: external.root).revision == external.revision)
            }
        }
    }

    @Test func existingEditorIsNeverReplaced() async throws {
        try await CitationFixture.run { model, note, _ in
            model.openEditor(note.library, note.doc, [], opening: .background)
            let tab = try #require(model.editor(for: note.id))
            model.activateEditor(nil)
            let session = try await prepare(model, note)
            session.confirm(model)
            try await CitationFixture.settle(session, model)
            #expect(session.issue == CitationHandoff.blocked.message && model.activeEditorID == nil)
            #expect(!tab.hasEdits && tab.input.body == note.doc.body)
            model.releaseEditor(tab)
        }
    }

    @Test func cancellationAndLateResultsDoNotOpenOrCheckpoint() async throws {
        try await CitationFixture.run { model, note, _ in
            let session = try await prepare(model, note)
            session.confirm(model)
            session.clear()
            await Task.yield()
            #expect(model.editorTabs.isEmpty && !session.busy && session.preview == nil)
            session.start(model)
            try await CitationFixture.settle(session, model)
            let first = try #require(session.report?.findings.first)
            session.mark(first.id, included: true, in: model)
            session.prepare(model)
            try await CitationFixture.settle(session, model)
            session.confirm(model)
            model.checked.removeAll()
            try await CitationFixture.settle(session, model)
            #expect(session.issue == CitationUI.stale && model.editorTabs.isEmpty)
            #expect(try DraftStore.load(home: model.files.home).items.isEmpty)
        }
    }
}
