import Foundation
import IsleCore
import JavaScriptCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注子任务的客户范围")
struct FocusChildrenScopeTests {
    private enum Sample {
        static let root = "outline", group = "part", leaf = "proof", extra = "extra"
        static let first = "first", second = "second", folderName = "同名目录"
        static let project = PlanFacet(id: "book", path: [folderName, "校对"])
        static let tag = PlanFacet(id: "phase", path: ["初校"])
        static let context = FocusChildrenScope(filter: PlanFilter(customer: .init(folderID: first, tagID: tag.id)),
                                                known: true)
        static let legacy = FocusChildrenScope(filter: PlanFilter(), known: false)

        static func snapshot(folder: String = first, omit: String? = nil, adding: Bool = false,
                             done: Bool = false) -> OmniSnapshot {
            let ids = adding ? [root, group, leaf, extra] : [root, group, leaf]
            let folders = [first, second].map { OmniCatalog.Folder(id: $0, name: folderName, parentID: nil) }
            var book = OmniCatalog.Project(id: project.id, name: project.name, folderID: folder, status: .active)
            book.repeating = false
            book.completedByChildren = false
            let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: OmniActionFixture.revision)
            var meta = OmniCatalog.TaskMeta()
            meta.completedByChildren = false
            var parents = [group: root, leaf: group]
            if adding { parents[extra] = group }
            var directory = OmniCatalog(folders: folders, projects: [book], taskIDs: ids, parents: parents,
                                        tags: [tag], plannedDates: [:], displayOnly: [],
                                        completionStates: Dictionary(uniqueKeysWithValues: ids.map { ($0, state) }),
                                        taskMeta: Dictionary(uniqueKeysWithValues: ids.map { ($0, meta) }))
            if done { directory.taskMeta?[leaf] = .init(availability: .completed) }
            let items = ids.map { id in
                OmniPlanRecord(id: id, title: id, project: project, tags: id == omit ? [] : [tag],
                               planned: nil, due: nil, completed: done && id == leaf ? OmniActionFixture.start : nil,
                               status: done && id == leaf ? .completed : .open)
            }
            return OmniSnapshot(items: items, catalog: directory)
        }
    }
    private typealias S = Sample

    @Test("空白标题不阻止退出，也不带入下一次新建")
    func whitespaceDraft() throws {
        let draft = FocusChildrenDraft()
        let first = UUID(), next = UUID()
        try draft.begin(first)
        try draft.edit(" 　", for: first)
        #expect(!draft.hasPendingDraft)
        #expect(throws: Problem.self) { try draft.start(first) }
        try draft.begin(next)
        #expect(draft.title.isEmpty)
        try draft.edit(" \(S.extra)　", for: next)
        #expect(draft.hasPendingDraft)
        #expect(try draft.start(next) == S.extra)
    }

    @Test("本机父项恢复后不能显示或打开原客户标签以外的分支")
    func localRecovery() throws {
        let root = PlanItem(title: S.root, project: S.project, tags: [S.tag])
        let hidden = PlanItem(title: S.leaf, project: S.project, localParentID: root.id)
        let visible = PlanItem(title: S.group, project: S.project, tags: [S.tag], localParentID: root.id)
        let items = [root, hidden, visible]
        let catalog = S.snapshot().catalog
        var filter = S.context.filter
        filter.customer?.sources = .all
        filter.selected = [S.project.id]
        let session = FocusSessionState(item: root, returnFilter: filter, focusGroup: .project)
        let scoped = try FocusChildrenSnapshot(root: root, items: items, catalog: catalog,
                                               context: .init(session: session, group: .project))
        #expect(scoped.rows.map(\.item) == [visible])
        #expect(!scoped.contains(hidden))
        #expect(!FocusChildrenScope(session: session, group: .tag).known)
        let restored = FocusSessionState(resuming: session.checkpoint())
        let lost = FocusChildrenScope(session: restored, group: .project)
        #expect(!lost.known)
        #expect(throws: Problem.self) {
            try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, context: lost)
        }
    }

    @Test("父任务消失后保留输入，失败、过期回调和其他请求均不能覆盖或丢弃标题")
    func titleSurvivesRemoval() throws {
        let task = PlanItem(title: S.root)
        let session = FocusSessionState(item: task, returnFilter: S.context.filter)
        let draft = session.childDraft
        let prior = UUID(), next = UUID()
        try draft.begin(prior)
        try draft.edit(S.extra, for: prior)
        #expect(try draft.start(prior) == S.extra)
        draft.clear(prior)
        #expect(draft.hasPendingDraft)
        draft.finish(prior, saved: false)
        #expect(throws: Problem.self) { try draft.begin(next) }
        #expect(throws: Problem.self) { try draft.edit(S.leaf, for: next) }
        draft.clear(next)
        #expect(session.childDraft.title == S.extra)
        draft.clear(prior)
        #expect(!session.childDraft.hasPendingDraft)
        try draft.begin(next)
        try draft.edit(S.leaf, for: next)
        _ = try draft.start(next)
        draft.finish(prior, saved: true)
        #expect(draft.title == S.leaf)
        draft.finish(next, saved: true)
        #expect(!draft.hasPendingDraft)
    }

    @Test("客户限定标签与父链在显示、提交和回读阶段均须有效")
    func tagRestrictions() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(S.snapshot(), links: [])
        let root = try #require(store.items.first { $0.remoteID == S.root })
        let group = try #require(store.items.first { $0.remoteID == S.group })
        let add = try FocusChildrenRemote(group, title: S.extra, store: store, root: root, context: S.context)
        #expect(add.draft.values.tagIDs == [S.tag.id])
        try add.verify(S.snapshot(adding: true), receipt: S.extra)
        for id in [S.root, S.group, S.extra] {
            #expect(throws: Problem.self) {
                try add.verify(S.snapshot(omit: id, adding: true), receipt: S.extra)
            }
        }
        for id in [S.leaf, S.group] {
            try store.mergeSnapshot(S.snapshot(omit: id), links: [])
            let leaf = try #require(store.items.first { $0.remoteID == S.leaf })
            let view = try FocusChildrenSnapshot(root: root, items: store.items, catalog: store.catalog, context: S.context)
            #expect(!view.contains(leaf))
            #expect(!view.canAdd(leaf) && !view.canToggle(leaf))
            #expect(throws: Problem.self) {
                try FocusChildrenRemote(leaf, title: nil, store: store, root: root, context: S.context)
            }
        }
    }

    @Test("确认期间任务占位、归档换代或写入待核对时锁定对应请求")
    func staleConfirmation() async throws {
        try await SOPFixture.run { model, entry in
            let store = model.plans, links = model.taskLinks, sync = model.omniRefresh
            try store.mergeSnapshot(S.snapshot(), links: [])
            let root = try #require(store.items.first { $0.remoteID == S.root })
            let leaf = try #require(store.items.first { $0.remoteID == S.leaf })
            let session = FocusSessionState(item: root, returnFilter: S.context.filter)
            model.installFocus(session)
            defer { model.endFocusSession(reopenPlanner: false) }
            let view = try FocusChildrenSnapshot(root: root, items: store.items, catalog: store.catalog, context: S.context)
            let add = try FocusChildrenAction(.add, item: root, snapshot: view, version: store.generation,
                                               model: model, session: session)
            let toggle = try FocusChildrenAction(.toggle, item: leaf, snapshot: view, version: store.generation,
                                                  model: model, session: session)
            #expect(add.confirmationIssue(store: store, sync: sync, links: links) == nil)
            try links.reserve(id: UUID(), key: entry.id, anchor: nil, title: S.extra)
            #expect(add.confirmationIssue(store: store, sync: sync, links: links) == TaskLinkArchivePolicy.stale.message)
            #expect(toggle.confirmationIssue(store: store, sync: sync, links: links) == nil)
            try store.mergeSnapshot(S.snapshot(), links: links.items)
            #expect(toggle.confirmationIssue(store: store, sync: sync, links: links) == PlanArchivePolicy.stale.message)
            sync.wroteTask(.needsRefresh(OmniWritePolicy.reconcile))
            #expect(toggle.confirmationIssue(store: store, sync: sync, links: links) == OmniWritePolicy.pending.message)
        }
    }

    @Test("同名客户迁移和恢复档范围缺失时不使用全局工作范围替代")
    func folderAndRecovery() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(S.snapshot(), links: [])
        let root = try #require(store.items.first { $0.remoteID == S.root })
        let group = try #require(store.items.first { $0.remoteID == S.group })
        let add = try FocusChildrenRemote(group, title: S.extra, store: store, root: root, context: S.context)
        #expect(throws: Problem.self) {
            try add.verify(S.snapshot(folder: S.second, adding: true), receipt: S.extra)
        }
        for context in [S.legacy, S.context] {
            if context.known { try store.mergeSnapshot(S.snapshot(folder: S.second), links: []) }
            #expect(try store.preferences.workScope.resolve(catalog: store.catalog).includes(root))
            #expect(store.items.contains(root) && store.items.contains(group))
            #expect(throws: Problem.self) {
                try FocusChildrenSnapshot(root: root, items: store.items, catalog: store.catalog, context: context)
            }
            #expect(throws: Problem.self) {
                try FocusChildrenRemote(group, title: S.extra, store: store, root: root, context: context)
            }
        }
    }
}

extension FocusChildrenScopeTests {
    // A local interpreter receives the actual encoded packet as a value. No
    // shell, bundle lookup, Apple events or external data enter this test.
    private enum Host {
        enum Scenario: String { case unchanged, disabledAncestor, cycle, full, finalSlot }
        struct Reply: Decodable {
            let id: String?
            let failure: String?
            let writes: Int
        }
        static let probe = "simulate"
        static let rejection = "stale"
        static let program = #"""
        const Project = { Status: { Active: 'active' } }
        const Tag = { Status: { Active:'active', OnHold:'hold', Dropped:'dropped' } }
        let flattenedTasks, flattenedProjects, flattenedTags, writes, makeNode
        function Task(title, parent) {
            writes++
            return makeNode(title, parent, Date.now(), false, false)
        }
        Task.byIdentifier = id => flattenedTasks.find(row => row.id.primaryKey === id)
        function simulate(packet, mode, limit) {
            writes = 0
            const change = JSON.parse(packet.change)
            const route = change.execution.destination
            const identifier = primaryKey => ({primaryKey})
            const ancestor = {status:Tag.Status.Active, parent:null}
            const tag = {id:identifier(packet.tag), status:Tag.Status.Active, parent:ancestor}
            if (mode === 'disabledAncestor') ancestor.status = Tag.Status.Dropped
            if (mode === 'cycle') ancestor.parent = tag
            flattenedTags = [tag]
            let folder = null
            for (const id of route.folders.slice().reverse()) folder = {id:identifier(id), parent:folder}
            const project = {id:identifier(route.id), name:route.name, parentFolder:folder,
                status:Project.Status.Active, repetitionRule:null, dropDate:null,
                completed:false, completedByChildren:false}
            flattenedProjects = [project]
            makeNode = (id, parent, modified, group, done) => ({
                id:identifier(id), name:id, parent, project:null, containingProject:project,
                tags:[tag], modified:new Date(modified), hasChildren:group, completedByChildren:false,
                dropDate:null, plannedDate:null, dueDate:null, repetitionRule:null,
                completed:done, completionDate:done ? new Date(modified) : null,
                markComplete() { writes++; this.completed = true },
                markIncomplete() { writes++; this.completed = false }
            })
            flattenedTasks = []
            let parent = null
            for (const row of packet.parents.slice().reverse()) {
                parent = makeNode(row.id, parent, row.modified, row.group, false)
                flattenedTasks.push(parent)
            }
            if (change.id != null) {
                flattenedTasks.push(makeNode(change.id, parent, change.expectedModified, false, change.before.completed))
            }
            if (mode === 'full' || mode === 'finalSlot') {
                const count = mode === 'full' ? limit : limit - 1
                while (flattenedTasks.length < count) flattenedTasks.push({project:null})
                flattenedTasks.push({project})
            }
            const reply = JSON.parse(focusChild(packet))
            return JSON.stringify({...reply, writes})
        }
        """#

        static func run(_ remote: FocusChildrenRemote, _ scenario: Scenario) throws -> Reply {
            let bytes = try OmniAutomation.Clock.encode(remote.draft.change())
            let argument = try JSONSerialization.jsonObject(with: remote.encodePayload(bytes))
            let context = try #require(JSContext())
            context.evaluateScript(program)
            try #require(context.exception == nil)
            context.evaluateScript(FocusChildrenRemote.expression)
            try #require(context.exception == nil)
            let simulate = try #require(context.objectForKeyedSubscript(probe))
            let output = try #require(simulate.call(withArguments: [argument, scenario.rawValue, PlanPolicy.maxRemote])?.toString())
            try #require(context.exception == nil)
            return try JSONDecoder().decode(Reply.self, from: Data(output.utf8))
        }
    }

    @Test("任务修订未变但客户标签的上级停用或形成环时，完成和重开均不写入", arguments: [false, true])
    func liveTagChain(done: Bool) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(S.snapshot(done: done), links: [])
        let root = try #require(store.items.first { $0.remoteID == S.root })
        let leaf = try #require(store.items.first { $0.remoteID == S.leaf })
        let toggle = try FocusChildrenRemote(leaf, title: nil, store: store, root: root, context: S.context)
        for scenario in [Host.Scenario.disabledAncestor, .cycle] {
            let rejected = try Host.run(toggle, scenario)
            #expect(rejected.failure == Host.rejection && rejected.writes == .zero)
        }
        let accepted = try Host.run(toggle, .unchanged)
        #expect(accepted.id == S.leaf && accepted.writes == OmniWritePolicy.one)
    }

    @Test("最后一个宿主名额可以新建，满额时在构造任务前拒绝")
    func liveCapacity() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(S.snapshot(), links: [])
        let root = try #require(store.items.first { $0.remoteID == S.root })
        let add = try FocusChildrenRemote(root, title: S.extra, store: store, root: root, context: S.context)
        let rejected = try Host.run(add, .full)
        #expect(rejected.failure == Host.rejection && rejected.writes == .zero)
        let accepted = try Host.run(add, .finalSlot)
        #expect(accepted.id == S.extra && accepted.writes == OmniWritePolicy.one)
    }
}
