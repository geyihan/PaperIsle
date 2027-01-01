import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("专注页当前任务的子任务")
struct FocusChildrenTests {
    private enum Sample {
        static let context = FocusChildrenScope(filter: PlanFilter(), known: true)
        static let title = "校对索引"
        static let changed = "重排索引"
        static let completed = Date(timeIntervalSince1970: 1_800_000_000)
        static let firstLine = 1
        static let direct = 0, nested = 1, third = 2
        static let root = "indexRoot", group = "indexGroup", leaf = "indexLeaf", peer = "indexPeer"
        static let removed = "indexRemoved"
        static let project = "indexProject"
        static let revision: Int64 = 1_800_000_000_000
        static let padded = "  \(title)  "
        static let letter = "纸"
        static let limit = String(repeating: letter, count: PlanPolicy.maxTitle)
        static let invalidTitles = ["", "   ", "行\n分隔", "空\u{0}字符", limit + letter]
        static let order = [root, group, leaf, peer]
        static let parents = [group: root, leaf: group, peer: root]

        static func remote(_ id: String, status: PlanStatus = .todo) -> PlanItem {
            PlanItem(title: title, origin: .omniFocus, status: status, remoteID: id)
        }

        static func catalog(parents links: [String: String] = parents) -> OmniCatalog {
            OmniCatalog(folders: [], projects: [], taskIDs: order, parents: links)
        }

        static func writableCatalog(projects: [OmniCatalog.Project] = []) -> OmniCatalog {
            let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: revision)
            var meta = OmniCatalog.TaskMeta()
            meta.completedByChildren = false
            return OmniCatalog(folders: [], projects: projects, taskIDs: order, parents: parents,
                               tags: [], plannedDates: [:], displayOnly: [],
                               completionStates: Dictionary(uniqueKeysWithValues: order.map { ($0, state) }),
                               taskMeta: Dictionary(uniqueKeysWithValues: order.map { ($0, meta) }))
        }
    }

    private typealias S = Sample

    @Test func repeatingTaskDoesNotOfferInvalidSubtaskCreation() throws {
        var task = PlanItem(title: S.title)
        task.planned = S.completed
        task.localRepeat = LocalRepeat(seriesID: task.id, frequency: .daily)
        let snapshot = try FocusChildrenSnapshot(root: task, items: [task], catalog: nil, context: S.context)
        #expect(!snapshot.canAdd(task))
    }

    @Test func newChildIsLocatedOnlyAfterItsOccurrenceAppears() throws {
        let root = PlanItem(title: S.title)
        let children = (0...FocusChildrenUI.pageSize).map { _ in PlanItem(title: S.title, localParentID: root.id) }
        let index = try FocusChildrenHierarchy(root: root, items: [root] + children, catalog: nil)
        let child = try #require(index.rows.last?.item)
        let earlier = Array(index.rows.dropLast())
        #expect(FocusChildrenUI.offset(for: child.reviewIdentity, in: earlier) == nil)
        #expect(FocusChildrenUI.offset(for: child.reviewIdentity, in: index.rows) == FocusChildrenUI.pageSize)
        #expect(FocusChildrenUI.offset(for: UUID(), in: index.rows) == nil)
    }

    @Test("只展开当前本机分支，保留已取消的中间层、已完成的下级和同名兄弟")
    func localBranch() throws {
        let ancestor = PlanItem(title: S.title)
        let root = PlanItem(title: S.title, localParentID: ancestor.id)
        let other = PlanItem(title: S.title, localParentID: ancestor.id)
        let group = PlanItem(title: S.title, status: .cancelled, localParentID: root.id)
        let peer = PlanItem(title: S.title, localParentID: root.id)
        let child = PlanItem(title: S.title, status: .doing, localParentID: group.id)
        let leaf = PlanItem(title: S.title, status: .done, completed: S.completed, localParentID: child.id)
        let items = [leaf, group, peer, other, ancestor, child, root]
        let rows = try FocusChildrenHierarchy(root: root, items: items, catalog: nil).rows
        #expect(rows.map(\.item) == [group, child, leaf, peer])
        #expect(rows.map(\.id) == [group.id, child.id, leaf.id, peer.id])
        #expect(rows.map(\.parentID) == [root.id, group.id, child.id, root.id])
        #expect(rows.map(\.depth) == [S.direct, S.nested, S.third, S.direct])
        #expect(rows.map(\.hasChildren) == [true, true, false, false])
        let branch = try FocusChildrenHierarchy(root: child, items: items, catalog: nil)
        #expect(branch.ancestors == [group, root, ancestor])
        #expect(branch.rows.map(\.id) == [leaf.id])
        #expect(branch.rows.first?.depth == S.direct)
    }

    @Test("外部任务按目录顺序展开，本机同名任务及失联记录不混入")
    func externalOrder() throws {
        let root = S.remote(S.root), group = S.remote(S.group, status: .cancelled)
        let leaf = S.remote(S.leaf, status: .done), peer = S.remote(S.peer)
        var removed = S.remote(S.removed)
        removed.missing = true
        let local = PlanItem(title: S.title)
        let localChild = PlanItem(title: S.title, localParentID: local.id)
        let items = [peer, removed, local, leaf, group, localChild, root]
        let catalog = S.catalog()
        let rows = try FocusChildrenHierarchy(root: root, items: items, catalog: catalog).rows
        #expect(rows.map(\.item) == [group, leaf, peer])
        #expect(rows.map(\.parentID) == [root.id, group.id, root.id])
        #expect(rows.map(\.depth) == [S.direct, S.nested, S.direct])
        #expect(rows.map(\.hasChildren) == [true, false, false])
        let localRows = try FocusChildrenHierarchy(root: local, items: items, catalog: catalog).rows
        #expect(localRows.map(\.id) == [localChild.id])
    }

    @Test("Markdown 待办和末级任务都不借用其他同名分支")
    func noChildren() throws {
        let markdown = PlanItem(title: S.title, origin: .markdown, key: .init(library: UUID(), document: UUID()),
                                markdown: .init(line: S.firstLine, text: S.title, heading: nil))
        let root = PlanItem(title: S.title)
        let leaf = PlanItem(title: S.title, localParentID: root.id)
        for item in [markdown, leaf] {
            let tree = try FocusChildrenHierarchy(root: item, items: [root, leaf, markdown], catalog: nil)
            #expect(tree.rows.isEmpty)
        }
    }

    @Test("缺失、过期或重复的根记录不能用来定位分支")
    func staleOrAmbiguousRoot() {
        let root = PlanItem(title: S.title)
        var changed = root
        changed.title = S.changed
        for items in [[PlanItem](), [changed], [root, root]] {
            #expect(throws: Problem.self) {
                try FocusChildrenHierarchy(root: root, items: items, catalog: nil)
            }
        }
    }

    @Test("外部目录缺失、复盘标识冲突或当前任务已换期时拒绝读取旧分支")
    func externalIdentity() {
        let root = S.remote(S.root), group = S.remote(S.group), peer = S.remote(S.peer)
        var leaf = S.remote(S.leaf), next = root
        let items = [root, group, leaf, peer]
        next.reviewID = UUID()
        leaf.reviewID = root.reviewIdentity
        #expect(throws: Problem.self) { try FocusChildrenHierarchy(root: root, items: items, catalog: nil) }
        var removed = S.remote(S.peer)
        removed.missing = true
        #expect(throws: Problem.self) {
            try FocusChildrenHierarchy(root: root, items: items + [removed], catalog: S.catalog())
        }
        #expect(throws: Problem.self) {
            try FocusChildrenHierarchy(root: root, items: [root, group, leaf, peer], catalog: S.catalog())
        }
        #expect(throws: Problem.self) { try FocusChildrenHierarchy(root: next, items: items, catalog: S.catalog()) }
    }

    @Test("本机和外部循环、悬空关系均拒绝展示")
    func malformedGraphs() {
        var root = PlanItem(title: S.title)
        let child = PlanItem(title: S.title, localParentID: root.id)
        root.localParentID = child.id
        for items in [[root], [root, child]] {
            #expect(throws: Problem.self) {
                try FocusChildrenHierarchy(root: root, items: items, catalog: nil)
            }
        }
        let remote = S.remote(S.root)
        let items = [remote, S.remote(S.group), S.remote(S.leaf), S.remote(S.peer)]
        for parent in [S.leaf, S.removed] {
            var parents = S.parents
            parents[S.root] = parent
            #expect(throws: Problem.self) {
                try FocusChildrenHierarchy(root: remote, items: items, catalog: S.catalog(parents: parents))
            }
        }
    }

    @Test("最大合法深度完整展开，超出上限拒绝整条分支")
    func depthLimit() throws {
        let root = PlanItem(title: S.title)
        var items = [root]
        for _ in LocalTaskTree.Rule.rootDepth..<PlanPolicy.maxDepth {
            items.append(PlanItem(title: S.title, localParentID: items.last?.id))
        }
        let rows = try FocusChildrenHierarchy(root: root, items: items.reversed(), catalog: nil).rows
        #expect(rows.map(\.id) == items.dropFirst().map(\.id))
        #expect(rows.map(\.depth) == Array(rows.indices))
        let deepest = try #require(items.last)
        let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: nil, context: S.context)
        #expect(snapshot.canToggle(deepest))
        #expect(!snapshot.canAdd(deepest))
        let focused = try FocusChildrenSnapshot(root: deepest, items: items, catalog: nil, context: S.context)
        #expect(!focused.canAdd(deepest))
        items.append(PlanItem(title: S.title, localParentID: items.last?.id))
        #expect(throws: Problem.self) {
            try FocusChildrenHierarchy(root: root, items: items, catalog: nil)
        }
    }

    @Test("新建标题去除首尾空格，拒绝空白、换行、控制字符及超限输入")
    func titleValidation() throws {
        #expect(try FocusChildrenSnapshot.title(S.padded) == S.title)
        #expect(try FocusChildrenSnapshot.title(S.limit) == S.limit)
        for raw in S.invalidTitles {
            #expect(throws: Problem.self) { try FocusChildrenSnapshot.title(raw) }
        }
    }

    @Test("仅允许当前分支内仍一致的任务新增，完成和重开限未取消的末级子项")
    func localPermissions() throws {
        let root = PlanItem(title: S.title)
        let group = PlanItem(title: S.title, localParentID: root.id)
        let leaf = PlanItem(title: S.title, status: .doing, localParentID: group.id)
        let done = PlanItem(title: S.title, status: .done, completed: S.completed, localParentID: root.id)
        let cancelled = PlanItem(title: S.title, status: .cancelled, localParentID: root.id)
        let other = PlanItem(title: S.title)
        let items = [root, group, leaf, done, cancelled, other]
        let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: nil, context: S.context)
        #expect(items.filter(snapshot.canAdd) == [root, group, leaf])
        #expect(items.filter(snapshot.canToggle) == [leaf, done])
        var stale = leaf
        stale.note = S.changed
        #expect(!snapshot.canAdd(stale))
        #expect(!snapshot.canToggle(stale))
    }

    @Test("已完成或已取消的上级阻断下级操作", arguments: [PlanStatus.done, .cancelled])
    func closedAncestor(_ status: PlanStatus) throws {
        let root = PlanItem(title: S.title)
        let group = PlanItem(title: S.title, status: status, completed: status == .done ? S.completed : nil,
                             localParentID: root.id)
        let leaf = PlanItem(title: S.title, localParentID: group.id)
        let snapshot = try FocusChildrenSnapshot(root: root, items: [leaf, group, root], catalog: nil, context: S.context)
        #expect(!snapshot.canAdd(group))
        #expect(!snapshot.canToggle(group))
        #expect(!snapshot.canAdd(leaf))
        #expect(!snapshot.canToggle(leaf))
        let nested = try FocusChildrenSnapshot(root: leaf, items: [root, group, leaf], catalog: nil, context: S.context)
        #expect(!nested.canAdd(leaf))
    }

    @Test("待核对的文档任务和未同步回执各自占用最后一格，关联不可用也不能新增")
    func reservedCapacity() throws {
        let root = PlanItem(title: S.title)
        let leaf = PlanItem(title: S.changed, localParentID: root.id)
        let key = EntryKey(library: UUID(), document: UUID())
        var pending = TaskLink(id: UUID(), key: key, anchor: nil, title: S.title, created: S.completed)
        var items = [root, leaf]
        let lastSlot = PlanPolicy.maxItems - OmniWritePolicy.one
        items += (items.count..<lastSlot).map { _ in PlanItem(title: S.title) }
        func check(_ links: [TaskLink], available: Bool = true) throws -> FocusChildrenSnapshot {
            try FocusChildrenSnapshot(root: root, items: items, catalog: nil, context: S.context,
                                      links: links, linksAvailable: available)
        }
        #expect(try check([]).canAdd(root))
        let occupied = try check([pending])
        #expect(!occupied.canAdd(root) && occupied.canToggle(leaf))
        pending.remoteID = S.removed
        pending.status = .open
        pending.checked = S.completed
        #expect(try !check([pending]).canAdd(root))
        let unavailable = try FocusChildrenSnapshot(root: root, items: [root, leaf], catalog: nil,
                                                   context: S.context, linksAvailable: false)
        #expect(!unavailable.canAdd(root) && unavailable.canToggle(leaf))
    }

    @Test("外部收件箱允许继续新增和单项完成，换期后的同一任务标识不可重用")
    func remotePermissions() throws {
        let root = S.remote(S.root), group = S.remote(S.group), leaf = S.remote(S.leaf), peer = S.remote(S.peer)
        let items = [root, group, leaf, peer]
        let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: S.writableCatalog(), context: S.context)
        #expect(snapshot.canAdd(root))
        #expect(snapshot.canAdd(group))
        #expect(snapshot.canAdd(leaf))
        #expect(items.filter(snapshot.canToggle) == [leaf, peer])
        var advanced = leaf
        advanced.reviewID = UUID()
        #expect(!snapshot.canToggle(advanced))
        #expect(!snapshot.canAdd(advanced))
    }

    @Test("外部重开限于可核实的已完成末级，保留无完成时刻的只读行")
    func remoteReopen() throws {
        let root = S.remote(S.root), group = S.remote(S.group)
        var done = S.remote(S.leaf, status: .done)
        done.completed = S.completed
        let unknown = S.remote(S.peer, status: .done)
        var catalog = S.writableCatalog()
        catalog.taskMeta?[S.leaf] = .init(availability: .completed)
        catalog.taskMeta?[S.peer] = .init(availability: .completed)
        let items = [root, group, done, unknown]
        let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, context: S.context)
        #expect(snapshot.contains(unknown))
        #expect(items.filter(snapshot.canToggle) == [done])
        #expect(!snapshot.canAdd(done))
        catalog.taskMeta?[S.leaf] = .init(availability: .available)
        let inconsistent = try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, context: S.context)
        #expect(!inconsistent.canToggle(done))
    }

    @Test("旧目录、缺少任务元数据、无修订、重复、历史及联动完成均不能授权")
    func remoteRestrictions() throws {
        let root = S.remote(S.root), leaf = S.remote(S.leaf)
        let items = [root, S.remote(S.group), leaf, S.remote(S.peer)]
        var missing = S.writableCatalog()
        missing.taskMeta = nil
        var noRevision = S.writableCatalog()
        noRevision.completionStates?[S.leaf] = .init(repeating: false, past: false, modified: nil)
        var repeating = S.writableCatalog()
        repeating.completionStates?[S.root] = .init(repeating: true, past: false, modified: S.revision)
        var past = S.writableCatalog()
        past.completionStates?[S.group] = .init(repeating: false, past: true, modified: S.revision)
        var linked = S.writableCatalog()
        linked.taskMeta?[S.group]?.completedByChildren = true
        var unknown = S.writableCatalog()
        unknown.taskMeta?[S.group]?.completedByChildren = nil
        for catalog in [S.catalog(), missing, noRevision, repeating, past, linked, unknown] {
            let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, context: S.context)
            #expect(!snapshot.canAdd(leaf))
            #expect(!snapshot.canToggle(leaf))
        }
    }

    @Test("外部项目须活动、明确不重复且关闭子项完成联动")
    func projectPermissions() throws {
        var active = OmniCatalog.Project(id: S.project, name: S.title, folderID: nil, status: .active)
        active.repeating = false
        active.completedByChildren = false
        let items = S.order.map { id in
            PlanItem(title: S.title, origin: .omniFocus, project: .init(id: S.project, path: [S.title]), remoteID: id)
        }
        let root = try #require(items.first)
        let leaf = try #require(items.first(where: { $0.remoteID == S.leaf }))
        var paused = active, recurring = active, linked = active, unknown = active
        paused.status = .onHold
        recurring.repeating = true
        linked.completedByChildren = true
        unknown.repeating = nil
        for project in [active, paused, recurring, linked, unknown] {
            let catalog = S.writableCatalog(projects: [project])
            let snapshot = try FocusChildrenSnapshot(root: root, items: items, catalog: catalog, context: S.context)
            #expect(snapshot.canAdd(root) == (project == active))
            #expect(snapshot.canToggle(leaf) == (project == active))
        }
        let scope = PlanWorkScope(excludedProjects: [S.project])
        #expect(throws: Problem.self) {
            try FocusChildrenSnapshot(root: root, items: items, catalog: S.writableCatalog(projects: [active]), scope: scope, context: S.context)
        }
    }
}
