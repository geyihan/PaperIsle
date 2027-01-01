import Foundation
import IsleCore
@testable import IsleStorage
import Testing
@testable import PaperIsle

@Suite("计划提案草稿的二次确认")
@MainActor
struct MCPProposalTaskTests {
    private typealias Drafts = MCPProposalDrafts
    private typealias Preview = MCPProposalTask

    private enum Sample {
        static let client = "本机任务提案测试"
        static let proposal = "原始提案"
        static let title = "明天下午三点核对材料 30分钟"
        static let other = "独立任务"
        static let composed = "资料 é"
        static let decomposed = "资料 e\u{301}"
        static let day = "2031-06-19", time = "10:15", due = "2031-06-22T18:45:00+08:00"
        static let estimate = 45
        static let missingFolder = "missing"
        static let native = "局部来源", folder = "公开文章", hidden = "目录外文章", visible = "已授权文章"
        static let linked = "请核对 [[目录外文章]] 的结论"
    }

    private func approve(in model: Workspace, source entry: Entry, folder: UUID? = nil) async throws -> Drafts.Draft {
        let home = model.files.home
        let registry = MCPAccess.Registry(home: home)
        let issued = try registry.issue(name: Sample.client)
        try registry.allow(entry.library, for: issued.client, folderIDs: folder.map { Set([$0]) })
        let client = try #require(try registry.catalog().clients.first)
        let library = try #require(try client.grants.first?.load())
        let session = try MCPPlanAuthorization.load(client: client, registry: registry, home: home)
        let scope = try await session.prepare(in: model, customerID: nil)
        try await scope.preview(.init(projects: [SOPFixture.project], rights: [.proposals])).confirm(in: model)
        let access = try MCPPlanAuthorization.load(client: client, registry: registry, home: home)
        let grant = try #require(access.active)
        let project = try #require(access.activeProjects.first)
        let schedule = try MCPAccess.PlanSchedule(plannedDay: Sample.day, plannedTime: Sample.time,
                                                  dueAt: Sample.due, estimatedMinutes: Sample.estimate)
        let source = MCPAccess.ProposalSource(library: entry.id.library, document: entry.id.document,
                                              revision: library.revision)
        let proposal = try MCPAccess.PlanProposal(id: UUID(), revision: grant.generation, project: project.id,
                                                  title: Sample.proposal, schedule: schedule, sources: [source])
        let key = try #require(MCPAccess.Key(issued.token))
        let request = try registry.authorize(key)
        try request.pinPlan()
        try request.submitProposal(proposal)
        let citations = try access.citations(for: proposal)
        if folder != nil {
            #expect(library.revision != entry.library.revision)
            #expect(library.documents.map(\.id) == [source.document])
            #expect(library.documents.first?.references.isEmpty == true)
            let digest = try MCPAccess.ProposalCitation.scopedDigest(for: entry.doc)
            #expect(citations == [.init(source: source, title: entry.doc.title, scopedDigest: digest)])
            #expect(throws: Problem.self) {
                try access.decide(proposal, action: .approve(Sample.title), home: home,
                                  approving: [.init(source: source, title: entry.doc.title)])
            }
        } else {
            #expect(citations == [.init(source: source, title: entry.doc.title)])
        }
        #expect(throws: Problem.self) {
            try access.decide(proposal, action: .approve(Sample.title), home: home,
                              approving: [.init(source: source, title: Sample.other)])
        }
        #expect(try access.pending(home: home) == [proposal])
        #expect(try Drafts.load(home: home).isEmpty)
        try access.decide(proposal, action: .approve(Sample.title), home: home, approving: citations)
        #expect(try access.pending(home: home).isEmpty)
        try registry.remove(client)
        let draft = try #require(try Drafts.load(home: home).first)
        #expect(draft.id != proposal.id && draft.projectTitle == project.title)
        #expect(draft.citations == citations && draft.schedule == schedule)
        #expect(model.plans.items.isEmpty && model.taskLinks.items.isEmpty)
        return draft
    }

    private func legacy(in model: Workspace, title: String = Sample.title) throws -> Drafts.Draft {
        let home = model.files.home
        let record = ["id": UUID().uuidString, "title": title, "receipt": LibraryFormat.sha(Data(title.utf8))]
        let archive: [String: Any] = ["schema": Drafts.Rule.schema, "drafts": [record]]
        let bytes = try JSONSerialization.data(withJSONObject: archive, options: [.sortedKeys])
        try bytes.write(to: home.appending(path: Drafts.Rule.file))
        return try #require(try Drafts.load(home: home).first)
    }

    @Test("核准只保存草稿，移除客户端后仍可确认本机任务，保留排期和原文关联")
    func localAfterRevocation() async throws {
        try await SOPFixture.run { model, entry in
            let home = model.files.home
            let draft = try await approve(in: model, source: entry)
            let preview = try await Preview.prepare(draft, in: model)
            #expect(!preview.recovering && model.plans.items.isEmpty)
            try await preview.confirm(in: model)
            let saved = try #require(model.plans.items.first)
            #expect(saved.title == Sample.title && saved.id == draft.id)
            #expect(saved.origin == .local && saved.remoteID == nil && saved.project == nil)
            #expect(saved.key == nil && saved.markdown == nil && saved.documentKeys == [entry.id])
            #expect(saved.materials == [TaskMaterial(key: entry.id, anchor: nil)])
            let schedule = try #require(draft.schedule)
            let resolved = try schedule.resolved()
            #expect(saved.planned == resolved.day && saved.original == resolved.day)
            #expect(saved.plannedClock?.label == Sample.time && saved.due == resolved.due)
            #expect(saved.estimatedMinutes == Sample.estimate)
            #expect(PlanStore(home: home).items == [saved])
            #expect(try Drafts.load(home: home).isEmpty)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
            #expect(model.taskLinks.items.isEmpty && !model.omniWrites.busy)
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            await #expect(throws: Problem.self) { try await Preview.prepare(draft, in: model) }
            #expect(model.plans.items == [saved])
        }
    }

    @Test("旧存档按普通标题写入，不能把自然语言或外部项目当作创建指令")
    func titleOnly() async throws {
        try await SOPFixture.run { model, _ in
            let draft = try legacy(in: model)
            #expect(draft.schedule == nil && draft.citations == nil && draft.projectTitle == nil)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            let preview = try await Preview.prepare(draft, in: model)
            try await preview.confirm(in: model)
            #expect(model.plans.items == [PlanItem(id: draft.id, title: Sample.title)])
            #expect(try Drafts.load(home: model.files.home).isEmpty)
        }
    }

    @Test("标题字节变化、编辑中、计划版本变化、工作范围不可用均拦截旧确认")
    func changedInputs() async throws {
        try await SOPFixture.run { model, _ in
            let home = model.files.home
            let original = try legacy(in: model, title: Sample.composed)
            let preview = try await Preview.prepare(original, in: model)
            try Drafts.change(original, title: Sample.decomposed, home: home)
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(throws: Problem.self) { try Drafts.change(original, title: nil, home: home) }
            let edited = try #require(try Drafts.load(home: home).first)
            #expect(edited.title.utf8.elementsEqual(Sample.decomposed.utf8))
            let next = try await Preview.prepare(edited, in: model)
            model.editingPlan = true
            await #expect(throws: Problem.self) { try await next.confirm(in: model) }
            model.editingPlan = false
            #expect(model.plans.items.isEmpty)
            let other = PlanItem(title: Sample.other)
            try model.plans.save(other, replacing: nil)
            await #expect(throws: Problem.self) { try await next.confirm(in: model) }
            var settings = model.plans.preferences
            settings.workScope = .init(includedFolders: [Sample.missingFolder])
            try model.plans.configure(settings)
            await #expect(throws: Problem.self) { try await Preview.prepare(edited, in: model) }
            #expect(model.plans.items == [other])
            #expect(try Drafts.load(home: home) == [edited])
        }
    }

    @Test("任务已写入但清理中断，重试必须核对全部字段且不再写计划")
    func interruptedCleanup() async throws {
        try await SOPFixture.run { model, entry in
            let home = model.files.home
            let draft = try await approve(in: model, source: entry)
            let preview = try await Preview.prepare(draft, in: model)
            try model.plans.save(preview.item, replacing: nil)
            let saved = try #require(model.plans.items.first)
            let baseline = model.plans.reviewRevisionCheck()
            #expect(throws: Problem.self) {
                try Drafts.finish(draft, home: home, verifyPlan: { throw PlanArchivePolicy.stale })
            }
            let retry = try await Preview.prepare(draft, in: model)
            #expect(retry.recovering)
            try await retry.confirm(in: model)
            try baseline()
            #expect(model.plans.items == [saved])
            #expect(try Drafts.load(home: home).isEmpty)
            let collision = try legacy(in: model)
            let other = PlanItem(id: collision.id, title: Sample.other)
            try model.plans.save(other, replacing: nil)
            await #expect(throws: Problem.self) { try await Preview.prepare(collision, in: model) }
            #expect(try Drafts.load(home: home) == [collision])
            #expect(model.plans.items == [other, saved])
        }
    }

    @Test("确认前磁盘原文变化，来源和任务均不被覆盖")
    func staleSource() async throws {
        try await SOPFixture.run { model, entry in
            let draft = try await approve(in: model, source: entry)
            let preview = try await Preview.prepare(draft, in: model)
            var changed = entry.doc
            changed.body = Sample.other
            let updated = try LibraryStore.save(changed, in: entry.library)
            await #expect(throws: Problem.self) { try await preview.confirm(in: model) }
            #expect(model.plans.items.isEmpty)
            #expect(try Drafts.load(home: model.files.home) == [draft])
            #expect(try LibraryStore.load(at: entry.library.root).revision == updated.revision)
        }
    }

    @Test("原生 Markdown 局部授权按已核对的文档内容绑定，不以全库修订号替代目录修订号",
          arguments: [false, true])
    func scopedNativeMarkdown(changed: Bool) async throws {
        try await SOPFixture.run { model, _ in
            let home = model.files.home
            let root = home.appending(path: Sample.native, directoryHint: .isDirectory)
            let folder = LibraryFolder(name: Sample.folder)
            let hidden = Document(title: Sample.hidden, body: Sample.other)
            let visible = Document(title: Sample.visible, body: Sample.linked, folderID: folder.id,
                                   references: [Sample.hidden: hidden.id])
            var book = try LibraryStore.createMarkdown(at: root, name: Sample.native)
            book = try LibraryStore.organize(.create(folder), in: book)
            book = try LibraryStore.save(hidden, in: book)
            book = try LibraryStore.save(visible, in: book)
            try await model.addLibrary(url: root)
            let key = EntryKey(library: book.id, document: visible.id)
            let entry = try #require(model.materialEntry(key))
            #expect(entry.doc.references[Sample.hidden] == hidden.id)
            let draft = try await approve(in: model, source: entry, folder: folder.id)
            let bytes = try Data(contentsOf: home.appending(path: Drafts.Rule.file))
            #expect(bytes.range(of: Data(hidden.id.uuidString.utf8)) == nil)
            #expect(bytes.range(of: Data(Sample.linked.utf8)) == nil)
            if changed {
                var modified = entry.doc
                modified.body = Sample.other
                let updated = try LibraryStore.save(modified, in: entry.library)
                let refresh = try MarkdownRefresh(next: updated, prior: entry.library)
                model.applyMarkdown(refresh, to: Shelf(library: entry.library, mode: entry.mode).mount)
                await #expect(throws: Problem.self) {
                    let preview = try await Preview.prepare(draft, in: model)
                    try await preview.confirm(in: model)
                }
                #expect(model.plans.items.isEmpty)
                #expect(try Drafts.load(home: home) == [draft])
            } else {
                let preview = try await Preview.prepare(draft, in: model)
                try await preview.confirm(in: model)
                #expect(model.plans.items.first?.documentKeys == [key])
                #expect(try Drafts.load(home: home).isEmpty)
            }
        }
    }
}
