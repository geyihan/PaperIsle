import Foundation
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("项目结案笔记与本机关联")
@MainActor
struct CloseoutNoteTests {
    private struct Proposal {
        let input: DeliveryInput
        let draft: DeliveryDraft
        let output: PlanReport
        let book: ReportJournal
        let permit: OmniAutomation.Permit

        @MainActor func prepare(_ model: Workspace, override: PlanReport? = nil) async throws -> CloseoutSession {
            try await CloseoutSession.prepare(input: input, draft: draft, approved: override ?? output,
                                               book: book, permit: permit, model: model)
        }
    }

    private func proposal(_ model: Workspace, material: EntryKey? = nil, offline: Bool = false,
                          id: UUID = UUID(), audience: DeliveryDraft.Audience = .external) throws -> Proposal {
        let store = model.plans
        let project = SOPFixture.project
        if let material {
            try store.setProjectDocument(material, projectID: project, linked: true, version: store.generation)
        }
        if offline {
            try store.setProjectDocument(.init(library: UUID(), document: UUID()), projectID: project,
                                         linked: true, version: store.generation)
        }
        let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                    filter: .init(project: .project(project)))
        let input = try DeliveryInput(store: store, shelves: model.shelves, context: context)
        var draft = DeliveryDraft()
        draft.external.summary = "已完成交接"
        draft.team.summary = "仅内部可见"
        draft.audience = audience
        if let material { draft.selection.materials.insert(material) }
        let output = try input.load().report(draft, asOf: input.opened)
        let entry = ReportEntry(id: id, context: context, source: input.source,
                                content: .delivery(draft), snapshot: "旧快照不应输出")
        let book = try ReportArchive(home: model.files.home).save(entry, id: UUID(), expected: nil, checkpoint: true)
        return Proposal(input: input, draft: draft, output: output, book: book, permit: model.omniRefresh.permit)
    }

    private func render(_ state: CloseoutSession, _ model: Workspace) {
        for (scheme, width) in [(ColorScheme.light, CloseoutUI.compact), (ColorScheme.dark, CloseoutUI.size.width)] {
            let sheet = CloseoutSheet(model: model, session: state) { Issue.record("未点击保存") }
            let host = NSHostingView(rootView: sheet.environment(\.colorScheme, scheme).frame(width: width))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width == width && host.fittingSize.height == CloseoutUI.size.height)
        }
    }

    @Test(arguments: [DeliveryDraft.Audience.external, .team])
    func verifiedAudienceSavedOnceAndLinkedSeparately(audience: DeliveryDraft.Audience) async throws {
        try await SOPFixture.run { model, entry in
            let p = try proposal(model, material: entry.id, offline: true, audience: audience)
            let state = try await p.prepare(model)
            let key = state.source.key
            let original = model.plans.projectDocuments
            let generation = model.plans.generation
            #expect(state.body.hasPrefix(p.output.body) && !state.body.contains("旧快照"))
            #expect(state.body.contains("仅内部可见") == (audience == .team))
            #expect(state.body.contains("已完成交接") == (audience == .external))
            #expect(state.body.contains(entry.id.link) == (audience == .team))
            #expect(state.body.contains(entry.doc.title) && !state.body.contains(entry.doc.body))
            #expect(state.omissions != nil && !state.body.contains("不可用资料"))
            #expect(state.source.projectLabel.contains(SOPFixture.project))
            #expect(!state.body.contains(state.source.projectLabel))
            #expect(!state.edited && model.materialEntry(key) == nil)
            await #expect(throws: (any Error).self) { try await state.link(in: model) }
            render(state, model)
            state.title = "本次复盘"
            state.body += "\n\n补充结论"
            #expect(state.edited)
            let first = Task { @MainActor in try? await state.save(in: model) }
            let second = Task { @MainActor in try? await state.save(in: model) }
            let a: Void? = await first.value, b: Void? = await second.value
            #expect(a != nil || b != nil)
            try await state.save(in: model)
            let saved = try #require(state.saved)
            let persisted = try LibraryStore.load(at: entry.library.root)
            #expect(persisted.revision == saved.revision && persisted.documents.count == 2)
            #expect(persisted.documents.first { $0.id == key.document }?.body == state.body)
            #expect(model.materialEntry(key)?.doc.title == state.title && model.editor(for: key) == nil)
            #expect(model.plans.generation == generation && model.plans.projectDocuments == original)
            #expect(!state.linked && model.taskLinks.items.isEmpty)
            render(state, model)
            try await state.link(in: model)
            try await state.link(in: model)
            #expect(state.linked && model.plans.generation != generation)
            let links = try #require(model.plans.projectDocuments[SOPFixture.project])
            #expect(links.filter { $0 == key }.count == 1 && links.contains(entry.id))
            #expect(try LibraryStore.load(at: entry.library.root).revision == saved.revision)
            #expect(try ReportArchive(home: model.files.home).read(p.book.id).revision == p.book.revision)
        }
    }

    @Test func resumedOutlineToApprovedDeliveryAndLocalNote() async throws {
        try await SOPFixture.run { model, entry in
            let host = SOPDispatchTests.Host(model.files.home)
            let preview = try await SOPPreview.prepare(entry, in: model, customer: nil)
            let selection = Set(preview.outline.nodes.prefix(2).map(\.id))
            let start = try host.journal.begin(host.journal.read(), preview: preview, project: SOPFixture.project,
                                               selection: selection, model: model)
            _ = try await SOPDispatch.submit(start, preview: preview, model: model,
                                             writer: host.writer(#"{"id":"root"}"#), reader: host.reader())
            let resumed = SOPSession(model: model, customer: nil, writer: host.writer(#"{"id":"first"}"#),
                                     reader: host.reader(2))
            resumed.open()
            let inspect = try #require(resumed.start(.resume))
            await inspect.value
            let next = try #require(resumed.review)
            let submit = try #require(resumed.start(.submit(next.id)))
            await submit.value
            let finished = try host.journal.read()
            try #require(finished.run?.complete == true)
            let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                        filter: .init(project: .project(SOPFixture.project)))
            let input = try DeliveryInput(store: model.plans, shelves: model.shelves, context: context)
            let page = try input.load()
            try #require(page.parents == 1 && page.records.count == 1)
            var draft = DeliveryDraft()
            draft.external.records = Set(page.records.map(\.id))
            let report = try page.report(draft, asOf: input.opened)
            let archived = ReportEntry(context: context, source: input.source, content: .delivery(draft),
                                       snapshot: report.markdown)
            let book = try ReportArchive(home: model.files.home).save(archived, id: UUID(), expected: nil, checkpoint: true)
            let note = try await CloseoutSession.prepare(input: input, draft: draft, approved: report, book: book,
                                                         permit: model.omniRefresh.permit, model: model)
            #expect(note.body.contains("复核") && !note.body.contains(entry.doc.body))
            try await note.save(in: model)
            try await note.link(in: model)
            #expect(model.plans.projectDocuments[SOPFixture.project] == [note.source.key])
            #expect(try host.journal.read() == finished)
            #expect(host.history == ["交付@-", "read@root", "复核@root", "read@first"])
            #expect(model.materialEntry(entry.id)?.doc.body == entry.doc.body)
        }
    }

    @Test func preexistingUUIDAndCompetingSessionDoNotOverwriteOrDuplicate() async throws {
        try await SOPFixture.run { model, entry in
            let collision = try proposal(model, id: entry.doc.id)
            await #expect(throws: (any Error).self) { try await collision.prepare(model) }
            let p = try proposal(model)
            let a = try await p.prepare(model)
            let b = try await p.prepare(model)
            try await a.save(in: model)
            b.body = "另一个窗口的文字"
            await #expect(throws: (any Error).self) { try await b.save(in: model) }
            await #expect(throws: (any Error).self) { try await p.prepare(model) }
            let result = try LibraryStore.load(at: entry.library.root)
            #expect(result.documents.count == 2)
            #expect(result.documents.first { $0.id == entry.doc.id } == entry.doc)
            #expect(result.documents.first { $0.id == a.source.key.document }?.body == a.body)
        }
    }

    @Test func mismatchedPreviewMalformedEditsCancellationAndRevocationFailBeforeSave() async throws {
        try await SOPFixture.run { model, entry in
            let p = try proposal(model)
            let altered = PlanReport(title: p.output.title, body: "未被核准", markdown: p.output.markdown)
            await #expect(throws: (any Error).self) { try await p.prepare(model, override: altered) }
            let state = try await p.prepare(model)
            for invalid in ["", " \n", "\u{0}", String(repeating: "字", count: Policy.maxNote + 1)] {
                state.body = invalid
                await #expect(throws: (any Error).self) { try await state.save(in: model) }
            }
            state.body = state.initialBody
            for invalid in ["", "换\n行", String(repeating: "a", count: Policy.maxName + 1)] {
                state.title = invalid
                await #expect(throws: (any Error).self) { try await state.save(in: model) }
            }
            state.title = state.initialTitle
            let job = Task { @MainActor in try await state.save(in: model) }
            job.cancel()
            await #expect(throws: CancellationError.self) { try await job.value }
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            await #expect(throws: (any Error).self) { try await state.save(in: model) }
            #expect(!state.busy && state.saved == nil && !state.linked)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test(arguments: ["report", "disk", "scope"])
    func concurrentChangesStopBeforeWriting(change: String) async throws {
        try await SOPFixture.run { model, entry in
            let p = try proposal(model, material: entry.id)
            let state = try await p.prepare(model)
            switch change {
            case "report":
                var next = p.book.current
                next.id = UUID()
                _ = try ReportArchive(home: model.files.home).save(next, id: p.book.id,
                                                                  expected: p.book.revision, checkpoint: true)
            case "disk":
                var changed = entry.doc
                changed.title = "已经变化"
                _ = try LibraryStore.save(changed, in: entry.library)
            default:
                var prefs = model.plans.preferences
                prefs.workScope = PlanWorkScope(excludedProjects: [SOPFixture.project])
                try model.plans.configure(prefs)
            }
            await #expect(throws: (any Error).self) { try await state.save(in: model) }
            #expect(state.saved == nil && !state.busy)
            #expect(try LibraryStore.load(at: entry.library.root).documents.count == 1)
        }
    }

    @Test(arguments: ["disk", "plan", "access"])
    func failedAssociationRetainsNoteAndOriginalLinks(change: String) async throws {
        try await SOPFixture.run { model, entry in
            let p = try proposal(model, material: entry.id)
            let state = try await p.prepare(model)
            let original = model.plans.projectDocuments
            try await state.save(in: model)
            let saved = try #require(state.saved)
            switch change {
            case "plan":
                try model.plans.save(PlanItem(title: "其他计划"), replacing: nil)
            case "disk":
                let library = try LibraryStore.load(at: entry.library.root)
                _ = try LibraryStore.save(Document(title: "另一个窗口", body: "新的内容"), in: library)
            default:
                try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            }
            await #expect(throws: (any Error).self) { try await state.link(in: model) }
            #expect(state.saved != nil && !state.busy && !state.linked && model.plans.projectDocuments == original)
            let persisted = try LibraryStore.load(at: entry.library.root)
            #expect(persisted.documents.first { $0.id == saved.document.id }?.body == saved.document.body)
            #expect(model.taskLinks.items.isEmpty)
        }
    }
}
