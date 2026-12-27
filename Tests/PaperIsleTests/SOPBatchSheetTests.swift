import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目批次逐项核对与失败续建", .serialized)
struct SOPBatchSheetTests {
    private enum Sample {
        static let project = "work", next = "next", receipt = #"{"id":"root"}"#
        static let template = "- 交付\n  - 复核"
        static let reply = #"""
        {"folderCount":0,"folders":[],"projectCount":2,
         "projects":[{"id":"work","name":"项目","folderID":null,"status":"active"},
                     {"id":"next","name":"后续","folderID":null,"status":"active"}],
         "tagCount":0,"tags":[],"count":1,
         "items":[{"id":"root","title":"交付","project":{"id":"work","path":["项目"]},
                   "tags":[],"status":"open","planned":null,"due":null,"completed":null,
                   "parentID":null,"displayOnly":false}]}
        """#
    }

    private func fixture(saveAll: Bool = true, _ test: (Workspace, EntryKey, ProjectTemplateBatch,
                                                           SOPBatchSession) async throws -> Void) async throws {
        try await SOPFixture.run { model, source in
            let projects: [OmniCatalog.Project] = [
                .init(id: Sample.project, name: "项目", folderID: nil, status: .active),
                .init(id: Sample.next, name: "后续", folderID: nil, status: .active)
            ]
            let catalog = OmniCatalog(folders: [], projects: projects, taskIDs: [], parents: [:],
                                      tags: [], plannedDates: [:], displayOnly: [])
            try model.plans.mergeSnapshot(.init(items: [], catalog: catalog), links: [])
            let directory = try SOPProjects(items: [], catalog: catalog, work: .init(), customer: nil)
            let batch = try ProjectTemplateBatch(directory: directory, ids: projects.map(\.id),
                                                  pattern: Sample.template, customer: "示例客户",
                                                  start: ActionFixture.now, calendar: .current)
            for entry in batch.entries where saveAll || entry.id == Sample.project {
                let output = try #require(entry.template.documents.first)
                let note = try ProjectTemplateNote(model: model, customer: nil, project: entry.project,
                                                   library: source.id.library, output: output)
                try await note.save(model)
            }
            let state = SOPBatchSession(model: model, customer: nil, batch: batch, library: source.id.library)
            try await test(model, source.id, batch, state)
        }
    }

    private func reload(_ state: SOPBatchSession) async throws {
        let task = try #require(state.load())
        #expect(state.load() == nil)
        await task.value
    }

    @Test func savedBatchCannotFollowAnotherMountOrReassignedDocuments() async throws {
        try await fixture { model, key, batch, session in
            let source = try #require(model.materialEntry(key))
            let foreign = Mount(id: key.library, path: model.files.home.path, mode: source.mode)
            let swapped = SOPBatchSession(model: model, customer: nil, batch: batch, library: key.library,
                                          expectedMount: foreign)
            try await reload(swapped)
            #expect(swapped.rows.isEmpty && swapped.issue != nil)
            await #expect(throws: (any Error).self) { try await swapped.prepare(Sample.project) }

            let first = try await session.prepare(Sample.project)
            let next = try await session.prepare(Sample.next)
            let target = try #require(batch.entries.first { $0.id == Sample.next })
            let attached = PlanItem(title: "另一个项目的资料", project: target.project,
                                    materials: [.init(key: first.preview.source.key, anchor: nil)])
            try model.plans.save(attached, replacing: nil)
            try await reload(session)
            #expect(session.rows.map(\.status) == [.changed, .available])
            await #expect(throws: (any Error).self) { try await session.prepare(Sample.project) }
            let original = try #require(batch.entries.first)
            let output = try #require(original.template.documents.first)
            #expect(throws: (any Error).self) {
                try ProjectTemplateNote(model: model, customer: nil, project: original.project,
                                        library: key.library, output: output)
            }
            try await model.organize(.addTags([next.preview.source.key.document], ["已调整"]), in: source.library)
            try await reload(session)
            #expect(session.rows.map(\.status) == [.changed, .changed])
            await #expect(throws: (any Error).self) { try await session.prepare(Sample.next) }
            #expect(try SOPJournal(home: model.files.home).read().run == nil)
            #expect(model.plans.projectDocuments.isEmpty)
        }
    }

    @Test func singleConfirmationAndClosingTheRunUnlockTheNextProject() async throws {
        try await fixture { model, key, batch, session in
            try await reload(session)
            #expect(session.rows.map(\.status) == [.available, .available])
            let job = try #require(session.load(project: Sample.project))
            #expect(session.load(project: Sample.next) == nil)
            await job.value
            let route = try #require(session.route)
            #expect(route.preview.source.key.document == batch.entries.first?.template.documents.first?.id)
            #expect(route.preview.source.key.library == key.library)
            let host = SOPDispatchTests.Host(model.files.home)
            let first = try #require(route.preview.outline.nodes.first)
            let ready = try host.journal.begin(host.journal.read(), preview: route.preview, project: route.project,
                                                selection: [first.id], model: model)
            let saved = try await SOPDispatch.submit(ready, preview: route.preview, model: model,
                                                      writer: host.writer(Sample.receipt),
                                                      reader: OmniPlanReader { Data(Sample.reply.utf8) })
            #expect(saved.run?.complete == true && host.history == ["交付@-"])
            session.route = nil
            try await reload(session)
            #expect(session.rows.map(\.status) == [.resume, .occupied])
            #expect(session.load(project: Sample.next) == nil)
            _ = try host.journal.close(saved)
            try await reload(session)
            #expect(session.rows.map(\.status) == [.bound, .available])
            let next = try await session.prepare(Sample.next)
            #expect(next.project == Sample.next && next.preview.source.key != route.preview.source.key)
            #expect(host.history == ["交付@-"] && model.plans.items.count == 1)
        }
    }

    @Test func uncertainRunCanOnlyBeInspectedFromItsOwnSourceAndNeverResent() async throws {
        try await fixture { model, key, batch, state in
            let host = SOPDispatchTests.Host(model.files.home)
            let route = try await state.prepare(Sample.project)
            let view = route.preview
            let start = try host.journal.begin(host.journal.read(), preview: view, project: route.project,
                                                selection: Set(view.outline.nodes.map(\.id)), model: model)
            let pending = try host.journal.reserve(start, preview: view, model: model)
            let reopened = SOPBatchSession(model: model, customer: nil, batch: batch, library: key.library)
            try await reload(reopened)
            #expect(reopened.rows.map(\.status) == [.resume, .occupied])
            await #expect(throws: (any Error).self) { try await reopened.prepare(Sample.next) }
            let same = try await reopened.prepare(Sample.project)
            let session = SOPSession(model: model, customer: nil, writer: host.writer(Sample.receipt),
                                     reader: host.reader(), preview: same.preview, lockedProject: same.project)
            session.open()
            defer { session.cancel() }
            let inspect = try #require(session.start(.resume))
            await inspect.value
            let progress = try #require(session.review)
            let attempt = try #require(session.start(.submit(progress.id)))
            await attempt.value
            #expect(try host.journal.read() == pending)
            #expect(host.history.isEmpty && session.problem != nil && model.plans.items.isEmpty)
        }
    }

    @Test func unrelatedRunInSameProjectBlocksAnAlreadyListedSource() async throws {
        try await fixture { model, key, _, state in
            try await reload(state)
            let other = try #require(model.materialEntry(key))
            let view = try await SOPPreview.prepare(other, in: model, customer: nil)
            let journal = SOPJournal(home: model.files.home)
            let active = try journal.begin(journal.read(), preview: view, project: Sample.project,
                                           selection: Set(view.outline.nodes.map(\.id)), model: model)
            await #expect(throws: (any Error).self) { try await state.prepare(Sample.project) }
            #expect(try journal.read() == active)
            try await reload(state)
            #expect(state.rows.allSatisfy { $0.status == .occupied })
        }
    }

    @Test func unsavedOrExternallyEditedPlansAndScopeChangesFailClosed() async throws {
        try await fixture(saveAll: false) { model, key, batch, session in
            try await reload(session)
            #expect(session.rows.map(\.status) == [.available, .missing])
            await #expect(throws: (any Error).self) { try await session.prepare(Sample.next) }
            let scoped = SOPBatchSession(model: model, customer: .init(folderID: "absent"),
                                         batch: batch, library: key.library)
            try await reload(scoped)
            #expect(scoped.rows.isEmpty && scoped.issue != nil)
            let route = try await session.prepare(Sample.project)
            let source = try #require(model.materialEntry(route.preview.source.key))
            var changed = source.doc
            changed.body += "\n- 已变更"
            _ = try LibraryStore.save(changed, in: source.library)
            await #expect(throws: (any Error).self) { try await session.prepare(Sample.project) }
            #expect(try SOPJournal(home: model.files.home).read().run == nil)
        }
    }

    @Test func lightDarkCompactLayoutAndExternalRevocationDoNotTriggerWrites() async throws {
        try await fixture { model, key, batch, state in
            for (scheme, width) in [(ColorScheme.light, SOPBatchSheet.UI.compact), (.dark, SOPBatchSheet.UI.width)] {
                let sheet = SOPBatchSheet(model: model, customer: nil, batch: batch, library: key.library)
                let host = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme).frame(width: width))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.width == width && host.fittingSize.height == SOPBatchSheet.UI.height)
            }
            try await reload(state)
            try LocalState(examples: false).save(to: model.files.settings)
            await #expect(throws: (any Error).self) { try await state.prepare(Sample.project) }
            try await reload(state)
            #expect(state.rows.isEmpty && state.issue != nil && model.plans.items.isEmpty)
        }
    }
}
