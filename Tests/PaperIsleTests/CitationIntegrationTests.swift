import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
@Suite("引文核对跨阶段保护")
struct CitationIntegrationTests {
    private func prepare(_ model: Workspace, _ note: Entry) async throws -> CitationPanelSession {
        model.checked = [note.id]
        model.showCitationReview()
        let session = CitationPanelSession()
        session.start(model)
        try await CitationFixture.settle(session, model)
        let results = try #require(session.report?.findings)
        try #require(results.count == 2)
        for result in results { session.mark(result.id, included: true, in: model) }
        session.prepare(model)
        try await CitationFixture.settle(session, model)
        try #require(session.preview?.changes.count == 2)
        return session
    }

    private func savedInput(_ entry: Entry) throws -> DraftRecord {
        var input = EditorInput(library: entry.library, original: entry.doc, files: [], recovered: nil, asCopy: false)
        input.body = "另一个窗口正在撰写的内容"
        return try input.draft(id: UUID(), library: entry.library, original: entry.doc, existing: true)
    }

    @Test func draftAppearingOnDiskAfterPreviewIsPreserved() async throws {
        for original in [false, true] {
            try await CitationFixture.run { model, note, source in
                let session = try await prepare(model, note)
                let draft = try savedInput(original ? source : note)
                let store = try #require(model.drafts)
                _ = try store.saving(draft)
                session.confirm(model)
                try await CitationFixture.settle(session, model)
                #expect(session.issue == CitationHandoff.blocked.message)
                #expect(model.editorTabs.isEmpty && session.preview == nil)
                let current = try DraftStore.load(home: model.files.home)
                #expect(current.items == [draft])
                #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
            }
        }
    }

    @Test func byteChangeInArchiveDoesNotPassByDecodedEquality() async throws {
        try await CitationFixture.run { model, note, _ in
            let prior = try #require(model.drafts)
            let draft = try savedInput(note)
            let snapshot = try prior.saving(draft)
            let home = model.files.home
            try snapshot.verifyArchiveSnapshot(in: home)
            let path = home.appending(path: DraftPolicy.file)
            var data = try Data(contentsOf: path)
            data.append(contentsOf: "\n".utf8)
            try data.write(to: path, options: .atomic)
            #expect(try DraftStore.load(home: home).items == snapshot.items)
            #expect(throws: Problem.self) { try snapshot.verifyArchiveSnapshot(in: home) }
        }
    }

    @Test func switchingMountToReadOnlyDisablesPreviouslyVerifiedUpdate() async throws {
        try await CitationFixture.run(mounted: true) { model, note, _ in
            let session = try await prepare(model, note)
            let preview = try #require(session.preview)
            let pending = try CitationHandoff(preview, in: model)
            let verified = try await Task.detached { try pending.verify() }.value
            let mount = try #require(model.shelves.first(where: { $0.id == note.library.id })?.mount)
            try #require(mount.mode == .editor)
            try model.toggleWrite(mount)
            try await CitationFixture.settle(session, model)
            #expect(model.materialEntry(note.id)?.mode == .readOnly)
            #expect(throws: Problem.self) { try verified.open(in: model) }
            session.confirm(model)
            #expect(session.issue == CitationUI.stale && session.preview == nil)
            #expect(model.editorTabs.isEmpty && model.drafts?.items.isEmpty == true)
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
        }
    }

    @Test func verifiedHandoffCannotOutliveSelectionOrRefresh() async throws {
        try await CitationFixture.run { model, note, source in
            let session = try await prepare(model, note)
            let value = try #require(session.preview)
            let handoff = try CitationHandoff(value, in: model)
            let verified = try await Task.detached { try handoff.verify() }.value
            model.checked = [source.id]
            #expect(throws: Problem.self) { try verified.open(in: model) }
            model.checked = [note.id]
            model.search()
            try await CitationFixture.settle(session, model)
            #expect(throws: Problem.self) { try verified.open(in: model) }
            #expect(model.editorTabs.isEmpty && model.drafts?.items.isEmpty == true)
        }
    }

    @Test func busyDraftQueueAndPendingSyncDoNotMutateNote() async throws {
        try await CitationFixture.run { model, note, _ in
            let session = try await prepare(model, note)
            let preview = try #require(session.preview)
            try #require(model.editors.draftWrites.reserve())
            #expect(throws: Problem.self) { try CitationHandoff(preview, in: model) }
            model.editors.draftWrites.release()
            model.markdownNotice("测试中的外部更改", id: note.library.id)
            session.confirm(model)
            #expect(session.issue == CitationUI.stale)
            #expect(model.editorTabs.isEmpty && model.drafts?.items.isEmpty == true)
            #expect(try LibraryStore.load(at: note.library.root).revision == note.library.revision)
        }
    }
}
