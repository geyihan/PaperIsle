import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardScopeTests {
    typealias F = ActionFixture
    private enum Sample {
        static let root = "outline", group = "lesson", child = "practice", history = "lesson.1"
        static let sameTitle = "课程", personal = "笔记", topic = "复习", task = "检验练习"
        static let folder = OmniCatalog.Folder(id: "study", name: "学习", parentID: nil)
        static let project = PlanFacet(id: "course", path: [folder.name, sameTitle])
        static let logged: TimeInterval = 20
    }
    private typealias S = Sample

    @Test func executingLeafIsDistinctFromItsFolderAndEarlierInstance() throws {
        var rows = ["root","nested","waiting","next"].map(F.item)
        rows[2].tags = [F.wait]
        rows[3].reviewID = UUID()
        var catalog = F.catalog(rows, parents: ["nested":"root", "waiting":"nested", "next":"root"])
        catalog.taskMeta?["root"] = .init(sequential: true)
        var rules = ActionRules()
        rules.waitingTag = F.wait.id
        let local = PlanItem(title:"本机")
        let items = rows + [local]
        let board = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
            rules: rules, filter: .init(source: .local), now: F.now)
        #expect(board.order == [rows[2].id, rows[3].reviewIdentity, local.id])
        #expect(board.visible == [local.id])
        #expect(board.cards[rows[2].id]?.action == .waiting)
        #expect(board.cards[rows[2].id]?.parent == "nested")
        #expect(board.cards[rows[3].reviewIdentity]?.action == .blocked)
        #expect(board.cards[rows[3].id] == nil)
        #expect(board.parentTitles.isEmpty && board.parentLinks.isEmpty)
        let off = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: false, now: F.now)
        #expect(off.order == [local.id])
        #expect(off.retained.contains(rows[3].reviewIdentity))
        #expect(off.parentTitles.isEmpty && off.parentLinks.isEmpty)
        var prefs = PlanPreferences()
        prefs.workScope.excludedProjects = [F.facet.id]
        let limited = try TaskBoardScope(items: items, catalog: catalog, version: UUID(),
                                         enabled: true, preferences: prefs, now: F.now)
        #expect(limited.order == [local.id])
        #expect(limited.parentTitles.isEmpty && limited.parentLinks.isEmpty)
    }

    @Test("本机多层父链按标识关联，不依赖存储顺序或同名标题，不新增可执行卡片")
    func localHierarchy() throws {
        let first = PlanItem(title: S.sameTitle)
        let second = PlanItem(title: S.sameTitle)
        let nested = PlanItem(title: S.topic, localParentID: first.id)
        let exercise = PlanItem(title: S.task, localParentID: nested.id)
        let note = PlanItem(title: S.personal, localParentID: second.id)
        let board = try TaskBoardScope(items: [exercise, note, nested, second, first], catalog: nil,
                                       version: UUID(), enabled: false, now: F.now)
        #expect(board.parentLinks == [exercise.id: nested.id, nested.id: first.id, note.id: second.id])
        #expect(board.parentTitles == [first.id: first.title, second.id: second.title, nested.id: nested.title])
        #expect(board.cards[exercise.id]?.parent == nested.title)
        #expect(board.order == [exercise.id, note.id])
        #expect(board.visible == [exercise.id, note.id])
        #expect(board.loggedParents.isEmpty)
    }

    @Test("本机标签与取消状态阻断父链，被筛掉的上级不能经子卡或工时记录重新出现")
    func hiddenParent() throws {
        let root = PlanItem(title: S.sameTitle, tags: [F.wait])
        var middle = PlanItem(title: S.personal, localParentID: root.id)
        var group = PlanItem(title: S.topic, tags: [F.wait], localParentID: middle.id)
        let leaf = PlanItem(title: S.task, tags: [F.wait], localParentID: group.id)
        let sibling = PlanItem(title: S.task, tags: [F.wait], localParentID: middle.id)
        try group.recordWork(.init(kind: .manual, spans: [
            .init(start: F.now.addingTimeInterval(-S.logged), end: F.now)
        ]))
        for filtered in [true, false] {
            if !filtered { middle.status = .cancelled }
            let filter = PlanFilter(selected: filtered ? [F.wait.id] : [])
            let board = try TaskBoardScope(items: [root, middle, group, leaf, sibling], catalog: nil,
                                           version: UUID(), enabled: false, preferences: .init(group: .tag),
                                           filter: filter, now: F.now)
            #expect(board.parentLinks == [leaf.id: group.id])
            #expect(board.parentTitles == [root.id: root.title, group.id: group.title])
            #expect(board.visible == [leaf.id, sibling.id])
            #expect(board.cards[sibling.id]?.parent == nil)
            #expect(board.loggedParents.map(\.item.id) == [group.id])
            #expect(board.loggedParents.first?.parent == nil)
        }
    }

    @Test("外部父链使用各自执行标识，客户标签只命中子项时保留子项，不泄露上级")
    func customerHierarchy() throws {
        let root = PlanItem(reviewID: UUID(), title: S.root, origin: .omniFocus,
                            project: S.project, tags: [F.wait], remoteID: S.root)
        let nested = PlanItem(reviewID: UUID(), title: S.group, origin: .omniFocus,
                              project: S.project, remoteID: S.group)
        let child = PlanItem(reviewID: UUID(), title: S.child, origin: .omniFocus,
                             project: S.project, tags: [F.wait], remoteID: S.child)
        let rows = [root, nested, child]
        let base = F.catalog(rows, parents: [S.child: S.group, S.group: S.root])
        let project = OmniCatalog.Project(id: S.project.id, name: S.project.name, folderID: S.folder.id,
                                          status: .active)
        let catalog = OmniCatalog(folders: [S.folder], projects: [project], taskIDs: base.taskIDs,
                                  parents: base.parents, tags: base.tags, plannedDates: base.plannedDates,
                                  displayOnly: base.displayOnly, completionStates: base.completionStates,
                                  taskMeta: base.taskMeta, tagMeta: base.tagMeta)
        func board(tag: String?) throws -> TaskBoardScope {
            let filter = PlanFilter(customer: .init(folderID: S.folder.id, tagID: tag))
            return try TaskBoardScope(items: rows, catalog: catalog, version: UUID(), enabled: true,
                                      filter: filter, now: F.now)
        }
        let full = try board(tag: nil)
        #expect(full.parentTitles == [root.reviewIdentity: root.title, nested.reviewIdentity: nested.title])
        #expect(full.parentLinks == [child.reviewIdentity: nested.reviewIdentity, nested.reviewIdentity: root.reviewIdentity])
        let narrow = try board(tag: F.wait.id)
        #expect(narrow.visible == [child.reviewIdentity])
        #expect(narrow.parentTitles == [root.reviewIdentity: root.title])
        #expect(narrow.parentLinks.isEmpty && narrow.cards[child.reviewIdentity]?.parent == nil)
        let unrestricted = try TaskBoardProjection(scope: full, state: .init(), query: root.title)
        let queue = try #require(unrestricted.lanes.first { $0.id == .queue })
        #expect(queue.outline.rows.map(\.id) == [root.reviewIdentity, nested.reviewIdentity, child.reviewIdentity])
        let restricted = try TaskBoardProjection(scope: narrow, state: .init(), query: nested.title)
        #expect(restricted.displayed.isEmpty && restricted.lanes.allSatisfy { $0.outline.rows.isEmpty })
    }

    @Test("仅完成历史可按原执行分组，不跨到本期上级；已放弃项目不保留任何标题")
    func historyBoundary() throws {
        let current = F.item(S.root)
        var past = F.item(S.history)
        past.status = .done
        past.completed = F.now
        past.reviewID = UUID()
        var child = F.item(S.child)
        child.status = .done
        child.completed = F.now
        child.reviewID = UUID()
        let rows = [current, past, child]
        var base = F.catalog(rows, parents: [S.child: S.history, S.history: S.root])
        base.completionStates?[S.history] = .init(repeating: false, past: true, modified: nil)
        func board(_ status: OmniCatalog.ProjectStatus, history: Bool) throws -> TaskBoardScope {
            var project = try #require(base.projects.first)
            project.status = status
            let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: base.taskIDs, parents: base.parents,
                                      tags: base.tags, plannedDates: base.plannedDates, displayOnly: base.displayOnly,
                                      completionStates: base.completionStates, taskMeta: base.taskMeta, tagMeta: base.tagMeta)
            return try TaskBoardScope(items: rows, catalog: catalog, version: UUID(), enabled: true,
                                      now: F.now, includeCompletedHistory: history)
        }
        let active = try board(.active, history: true)
        #expect(active.parentLinks == [child.reviewIdentity: past.reviewIdentity])
        #expect(active.parentTitles[past.reviewIdentity] == past.title)
        #expect(active.cards[child.reviewIdentity]?.isHistorical == true)
        let currentOnly = try board(.active, history: false)
        #expect(currentOnly.parentLinks.isEmpty && currentOnly.parentTitles[past.reviewIdentity] == nil)
        let closed = try board(.done, history: true)
        #expect(closed.parentTitles == [past.reviewIdentity: past.title])
        #expect(closed.parentLinks == [child.reviewIdentity: past.reviewIdentity])
        let dropped = try board(.dropped, history: true)
        #expect(dropped.parentLinks.isEmpty && dropped.parentTitles.isEmpty && dropped.visible.isEmpty)
    }

    @Test func localLeavesAndClosedRows() throws {
        let root = PlanItem(title:"上级")
        var leaf = PlanItem(title:"下级", status:.done, completed:F.now)
        leaf.localParentID = root.id
        let cancelled = PlanItem(title:"放弃",status:.cancelled)
        let board = try TaskBoardScope(items:[root,leaf,cancelled], catalog:nil, version:UUID(), enabled:false, now:F.now)
        #expect(board.order == [leaf.id])
        #expect(board.cards[leaf.id]?.finished == true)
        #expect(board.cards[leaf.id]?.parent == root.title)
    }

    @Test func ambiguityAndScopeLossStopProjection() throws {
        let local = PlanItem(title:"本机")
        var external = F.item("remote")
        external.reviewID = local.id
        #expect(throws: Problem.self) {
            try TaskBoardScope(items:[external,local], catalog:F.catalog([external]), version:UUID(), enabled:true, now:F.now)
        }
        var prefs = PlanPreferences()
        prefs.workScope.includedFolders = ["unknown"]
        #expect(throws: Problem.self) {
            try TaskBoardScope(items:[local], catalog:nil, version:UUID(), enabled:false, preferences:prefs, now:F.now)
        }
    }
}
