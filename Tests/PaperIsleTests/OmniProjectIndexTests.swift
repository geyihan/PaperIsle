import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OmniProjectIndexTests {
    private typealias Index = OmniProjectIndex

    private enum Sample {
        static let root = OmniCatalog.Folder(id: "work", name: "工作", parentID: nil)
        static let customer = OmniCatalog.Folder(id: "east", name: "东区", parentID: root.id)
        static let other = OmniCatalog.Folder(id: "west", name: "西区", parentID: root.id)
        static let unused = OmniCatalog.Folder(id: "unused", name: "备选", parentID: nil)
        static let first = OmniCatalog.Project(id: "a", name: "交付", folderID: customer.id)
        static let second = OmniCatalog.Project(id: "b", name: first.name, folderID: other.id)
        static let empty = OmniCatalog.Project(id: "empty", name: "API 接入", folderID: customer.id)
        static let independent = OmniCatalog.Project(id: "work", name: "个人", folderID: nil)
        static let project = PlanFacet(id: first.id, path: [root.name, customer.name, first.name])
        static let sibling = PlanFacet(id: second.id, path: [root.name, other.name, second.name])
        static let parentID = "group", childID = "item", grandchildID = "subitem"
        static let monday = "2026-12-28", next = "2027-01-04"

        static func sunday() throws -> Date {
            let start = try WeekPolicy.decode(monday)
            return try #require(PlanPolicy.calendar.date(byAdding: .day, value: PlanPolicy.weekDays - 1, to: start))
        }

        static func item(_ id: String, project: PlanFacet? = project, status: PlanStatus = .todo,
                         planned: Date? = nil, completed: Date? = nil, extra: Bool = false) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: planned,
                     completed: completed, extra: extra, project: project, remoteID: id)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [customer, other, root, unused], projects: [first, second, empty, independent],
                        taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents)
        }

        static func index(_ rows: [PlanItem], parents: [String: String] = [:]) throws -> Index {
            // Local persistence order can differ from the source outline.
            try Index(catalog: catalog(rows, parents: parents), items: rows.reversed())
        }

        static func inbox(_ rows: [PlanItem], parents: [String: String] = [:],
                          protected: Set<String> = []) throws -> Index {
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: rows.compactMap(\.remoteID), parents: parents,
                                      tags: [], plannedDates: [:], displayOnly: protected)
            return try Index(catalog: catalog, items: rows.reversed())
        }
    }

    @Test func folderRollupKeepsEmptyNodesAndSeparatesDuplicatePathsAndIDNamespaces() throws {
        let day = try Sample.sunday()
        var missing = Sample.item("missing")
        missing.missing = true
        let first = Sample.item("first"), last = Sample.item("last")
        let index = try Sample.index([first, Sample.item("other", project: Sample.sibling), last,
                                      PlanItem(title: "本地任务", project: Sample.project),
                                      Sample.item("inbox", project: nil), missing])
        #expect(index.nodes.map(\.depth) == [0, 0, 1, 2, 2, 1, 2, 0, 0])
        #expect(index.nodes.map(\.count) == [1, 3, 2, 2, 0, 1, 1, 0, 0])
        #expect(index.nodes.map(\.hasChildren) == [false, true, true, false, false, true, false, false, false])
        #expect(index.nodes.first(where: { $0.id == .project(Sample.first.id) })?.path == Sample.project.fullName)
        let all = try index.page(selection: nil, scope: .all, collapsed: [], now: day)
        #expect(all.projectIDs == [Sample.first.id, Sample.empty.id, Sample.second.id, Sample.independent.id])
        #expect(all.rows.count == 3 && all.counts[.all] == 3)
        let customer = try index.page(selection: .folder(Sample.customer.id), scope: .all, collapsed: [], now: day)
        #expect(customer.projectIDs == [Sample.first.id, Sample.empty.id])
        #expect(customer.rows.map(\.id) == [first.id, last.id])
        let empty = try index.page(selection: .project(Sample.independent.id), scope: .all, collapsed: [], now: day)
        #expect(empty.rows.isEmpty && empty.total == 0 && empty.finished == 0)
        #expect(empty.counts.values.allSatisfy { $0 == .zero })
        #expect(empty.projectIDs == [Sample.independent.id])
        let unused = try index.page(selection: .folder(Sample.unused.id), scope: .all, collapsed: [], now: day)
        #expect(unused.rows.isEmpty && unused.projectIDs.isEmpty)
    }

    @Test func directorySearchRevealsPathsWithoutLosingCollapsedState() throws {
        let index = try Sample.index([])
        let folded: Set<Index.Key> = [.folder(Sample.root.id), .folder(Sample.other.id)]
        let visible = try index.visibleNodes(collapsed: folded, query: "")
        #expect(visible.map(\.id) == [.inbox, .folder(Sample.root.id), .folder(Sample.unused.id), .project(Sample.independent.id)])
        #expect(try index.visibleNodes(collapsed: folded, query: "收件箱").map(\.id) == [.inbox])
        let result = try index.visibleNodes(collapsed: folded, query: " api ")
        #expect(result.map(\.name) == [Sample.root.name, Sample.customer.name, Sample.empty.name])
        let matches = try index.visibleNodes(collapsed: folded, query: Sample.first.name)
        #expect(matches.map(\.id) == [.folder(Sample.root.id), .folder(Sample.customer.id), .project(Sample.first.id),
                                     .folder(Sample.other.id), .project(Sample.second.id)])
        let branch = try index.visibleNodes(collapsed: folded, query: Sample.customer.name)
        #expect(branch.map(\.name) == [Sample.root.name, Sample.customer.name, Sample.first.name, Sample.empty.name])
        #expect(try index.visibleNodes(collapsed: folded, query: "未知").isEmpty)
    }

    @Test func inboxHasItsOwnHierarchyScopesAndProgressOutsideProjectRollups() throws {
        let day = try Sample.sunday()
        let group = Sample.item(Sample.parentID, project: nil)
        let child = Sample.item(Sample.childID, project: nil, planned: day)
        let done = Sample.item(Sample.grandchildID, project: nil, status: .done, completed: day)
        let projectTask = Sample.item("project")
        let index = try Sample.index([done, group, child, projectTask],
                                     parents: [Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID])
        let projects = try index.page(selection: nil, scope: .all, collapsed: [], now: day)
        #expect(projects.rows.map(\.id) == [projectTask.id])
        #expect(projects.total == 1 && projects.finished == 0)
        #expect(projects.counts == [.all: 1, .today: 0, .completed: 0, .week: 0, .cancelled: 0])
        let inbox = try index.page(selection: .inbox, scope: .all, collapsed: [], now: day)
        #expect(inbox.projectIDs.isEmpty)
        #expect(inbox.rows.map(\.id) == [group.id, child.id, done.id])
        #expect(inbox.rows.map(\.depth) == [0, 1, 2])
        #expect(inbox.rows.map(\.hasChildren) == [true, true, false])
        #expect(inbox.total == 1 && inbox.finished == 1)
        #expect(inbox.counts == [.all: 3, .today: 1, .completed: 1, .week: 1, .cancelled: 0])
        #expect(inbox.rows.allSatisfy { !$0.editable && !$0.canAddChild })
        let folded = try index.page(selection: .inbox, scope: .all, collapsed: [group.id], now: day)
        #expect(folded.rows.map(\.id) == [group.id] && folded.counts == inbox.counts)
        let today = try index.page(selection: .inbox, scope: .today, collapsed: [group.id], now: day)
        #expect(today.rows.map(\.id) == [child.id])
        #expect(throws: Problem.self) {
            try Sample.index([group, projectTask], parents: [Sample.parentID: "project"])
        }
    }

    @Test func emptyCatalogStillHasInboxAndWriteAccessFollowsRemoteState() throws {
        let day = try Sample.sunday()
        let empty = try Sample.inbox([])
        #expect(empty.nodes.map(\.id) == [.inbox])
        #expect(try empty.page(selection: .inbox, scope: .all, collapsed: [], now: day).rows.isEmpty)
        let pending = Sample.item("pending", project: nil)
        let done = Sample.item("done", project: nil, status: .done, completed: day)
        let cancelled = Sample.item("cancelled", project: nil, status: .cancelled)
        let protected = Sample.item("protected", project: nil)
        let index = try Sample.inbox([pending, done, cancelled, protected], protected: ["protected"])
        let inbox = try index.page(selection: .inbox, scope: .all, collapsed: [], now: day)
        #expect(inbox.rows.map(\.editable) == [true, true, false])
        #expect(inbox.rows.map(\.canAddChild) == [true, false, false])
        #expect(inbox.counts[.all] == 3 && index.nodes.first?.count == 3)
        let history = try index.page(selection: .inbox, scope: .cancelled, collapsed: [], now: day)
        #expect(history.rows.map(\.id) == [cancelled.id])
        #expect(history.rows.allSatisfy { !$0.editable && !$0.canAddChild })
        #expect(history.total == 3 && history.finished == 1)
        #expect(try index.page(selection: nil, scope: .all, collapsed: [], now: day).rows.isEmpty)
    }

    @Test func dateFilterNeverAllowsAnExtraLevelBelowMaximumInboxDepth() throws {
        let day = try Sample.sunday()
        let ids = (0..<PlanPolicy.maxDepth).map { "i\($0)" }
        let parents = Dictionary(uniqueKeysWithValues: zip(ids.dropFirst(), ids))
        let rows = ids.map { Sample.item($0, project: nil, planned: day) }
        let index = try Sample.inbox(rows, parents: parents)
        let today = try index.page(selection: .inbox, scope: .today, collapsed: [], now: day)
        #expect(today.rows.allSatisfy { $0.depth == .zero && $0.editable })
        #expect(today.rows.dropLast().allSatisfy { $0.canAddChild })
        #expect(today.rows.last?.canAddChild == false)
    }

    @Test func foldingChangesOnlyVisibleRowsAndParentTasksDoNotInflateProgress() throws {
        let day = try Sample.sunday()
        let parent = Sample.item(Sample.parentID, status: .done)
        let child = Sample.item(Sample.childID)
        let leaf = Sample.item(Sample.grandchildID, status: .done, completed: day)
        let extra = Sample.item("extra", status: .done, completed: day, extra: true)
        let cancelled = Sample.item("cancelled", status: .cancelled)
        let index = try Sample.index([leaf, parent, child, extra, cancelled],
                                     parents: [Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID])
        let page = try index.page(selection: .project(Sample.first.id), scope: .all, collapsed: [], now: day)
        #expect(page.rows.map(\.id) == [parent.id, child.id, leaf.id, extra.id])
        #expect(page.rows.map(\.depth) == [0, 1, 2, 0])
        #expect(page.rows.map(\.hasChildren) == [true, true, false, false])
        #expect(page.total == 1 && page.finished == 1)
        let folded = try index.page(selection: nil, scope: .all, collapsed: [parent.id], now: day)
        #expect(folded.rows.map(\.id) == [parent.id, extra.id])
        #expect(folded.total == page.total && folded.finished == page.finished && folded.counts == page.counts)
        let completed = try index.page(selection: nil, scope: .completed, collapsed: [parent.id, child.id], now: day)
        #expect(completed.rows.map(\.id) == [leaf.id, extra.id])
        #expect(completed.counts[.all] == 4 && completed.counts[.completed] == 2)
        #expect(completed.counts[.cancelled] == 1)
        #expect(completed.rows.allSatisfy { !$0.hasChildren && $0.depth == .zero })
        #expect(completed.total == page.total && completed.finished == page.finished)
    }

    @Test func inheritedPlanOrdersOpenTasksWithoutChangingOutlineOrProgress() throws {
        let day = try Sample.sunday(), next = try WeekPolicy.decode(Sample.next)
        let laterTime = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: 1, to: day))
        var parent = Sample.item(Sample.parentID, planned: day)
        var later = Sample.item("later", planned: day)
        parent.remotePlan = day
        later.remotePlan = day
        let child = Sample.item(Sample.childID, status: .doing)
        let nested = Sample.item(Sample.grandchildID)
        let own = Sample.item("own", planned: next)
        let done = Sample.item("done", status: .done, completed: day)
        let cancelled = Sample.item("cancelled", status: .cancelled)
        let tasks = [later, parent, child, nested, own, done, cancelled]
        let parents = [Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID,
                       "own": Sample.parentID, "done": Sample.parentID, "cancelled": Sample.parentID]
        var catalog = Sample.catalog(tasks, parents: parents)
        catalog.tags = []
        catalog.displayOnly = []
        catalog.plannedDates = [Sample.parentID: day, "later": laterTime]
        let index = try Index(catalog: catalog, items: tasks.reversed())
        let project = Index.Key.project(Sample.first.id)
        let all = try index.page(selection: project, scope: .all, collapsed: [], now: day)
        #expect(all.rows.map(\.item) == [later, parent, child, nested, own, done])
        #expect(all.counts == [.all: 6, .today: 4, .completed: 1, .week: 4, .cancelled: 1])
        #expect(all.total == 4 && all.finished == 1)
        for scope in [Index.Scope.today, .week] {
            let page = try index.page(selection: project, scope: scope, collapsed: [parent.id], now: day)
            #expect(page.rows.map(\.item) == [parent, child, nested, later])
            #expect(page.rows.compactMap { $0.schedule?.time } == [day, day, day, laterTime])
            #expect(page.rows.compactMap { $0.schedule?.inherited } == [false, true, true, false])
            #expect(page.counts == all.counts && page.total == all.total && page.finished == all.finished)
        }
        let following = try index.page(selection: project, scope: .week, collapsed: [], now: next)
        #expect(following.rows.map(\.item) == [own])
    }

    @Test func dailyAndWeeklyScopesSeparatePlanDateFromCompletionDateAcrossYearBoundary() throws {
        let day = try Sample.sunday(), monday = try WeekPolicy.decode(Sample.monday)
        let next = try WeekPolicy.decode(Sample.next)
        let end = try #require(PlanPolicy.calendar.date(byAdding: .second, value: -1, to: next))
        let deferred = Sample.item("deferred", planned: next)
        let finished = Sample.item("done", status: .done, planned: monday, completed: day)
        let unplanned = Sample.item("noDate", status: .done, completed: end)
        let later = Sample.item("later", status: .done, planned: day, completed: next)
        let pending = Sample.item("open", planned: end)
        let cancelled = Sample.item("cancel", status: .cancelled, planned: day)
        var dueOnly = Sample.item("dueOnly")
        dueOnly.due = day
        let index = try Sample.index([deferred, finished, unplanned, later, pending, cancelled, dueOnly])
        let today = try index.page(selection: nil, scope: .today, collapsed: [], now: end)
        let done = try index.page(selection: nil, scope: .completed, collapsed: [], now: end)
        let week = try index.page(selection: nil, scope: .week, collapsed: [], now: end)
        #expect(today.rows.map(\.id) == [pending.id])
        #expect(done.rows.map(\.id) == [finished.id, unplanned.id])
        #expect(week.rows.map(\.id) == [finished.id, later.id, pending.id])
        #expect(week.counts == [.all: 6, .today: 1, .completed: 2, .week: 3, .cancelled: 1])
        #expect(week.counts == today.counts && week.counts == done.counts)
    }

    @Test("仅有取消记录的项目保留目录和文档入口，进度无分母，含临时取消项的历史可单独查看")
    func cancelledProjectHistory() throws {
        let day = try Sample.sunday()
        let parent = Sample.item(Sample.parentID, status: .cancelled, planned: day)
        let child = Sample.item(Sample.childID, status: .cancelled, planned: day, extra: true)
        let sibling = Sample.item(Sample.grandchildID, project: Sample.sibling)
        let index = try Sample.index([parent, child, sibling], parents: [Sample.childID: Sample.parentID])
        #expect(index.nodes.first { $0.id == .project(Sample.first.id) }?.count == 0)
        #expect(index.nodes.first { $0.id == .folder(Sample.customer.id) }?.count == 0)
        #expect(index.nodes.first { $0.id == .folder(Sample.root.id) }?.count == 1)
        let key = Index.Key.project(Sample.first.id)
        for scope in Index.Scope.allCases {
            let page = try index.page(selection: key, scope: scope, collapsed: [parent.id], now: day)
            #expect(page.total == 0 && page.finished == 0)
            #expect(page.projectIDs == [Sample.first.id])
            #expect(page.hasCancelled && page.scopes(selected: scope).contains(.cancelled))
            #expect(page.counts == [.all: 0, .today: 0, .completed: 0, .week: 0, .cancelled: 2])
            if scope == .cancelled {
                #expect(page.rows.map(\.id) == [parent.id, child.id])
                #expect(page.rows.allSatisfy { $0.depth == .zero && !$0.hasChildren })
            } else {
                #expect(page.rows.isEmpty)
            }
        }
        let other = try index.page(selection: .project(Sample.second.id), scope: .all, collapsed: [], now: day)
        #expect(!other.hasCancelled && !other.scopes(selected: .all).contains(.cancelled))
        #expect(other.scopes(selected: .cancelled).contains(.cancelled))
    }

    @Test("隐藏取消的中间任务后保留有效下级，折叠和末级计数保持一致")
    func survivingDescendants() throws {
        let day = try Sample.sunday()
        let parent = Sample.item(Sample.parentID)
        let child = Sample.item(Sample.childID, status: .cancelled)
        let grandchild = Sample.item(Sample.grandchildID, status: .done, completed: day)
        let parents = [Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID]
        let index = try Sample.index([parent, child, grandchild], parents: parents)
        let page = try index.page(selection: nil, scope: .all, collapsed: [child.id], now: day)
        #expect(page.rows.map(\.id) == [parent.id, grandchild.id])
        #expect(page.rows.map(\.depth) == [0, 1])
        #expect(page.rows.map(\.hasChildren) == [true, false])
        #expect(page.total == 1 && page.finished == 1)
        let collapsed = try index.page(selection: nil, scope: .all, collapsed: [parent.id], now: day)
        #expect(collapsed.rows.map(\.id) == [parent.id] && collapsed.counts == page.counts)
        let onlyChild = try Sample.index([parent, child], parents: [Sample.childID: Sample.parentID])
        let remaining = try onlyChild.page(selection: nil, scope: .all, collapsed: [], now: day)
        #expect(remaining.rows.map(\.id) == [parent.id] && remaining.rows.first?.hasChildren == false)
        #expect(remaining.total == 1 && remaining.finished == 0)
    }

    @Test func rejectsCorruptRowsStaleSelectionAndMalformedInputs() throws {
        let item = Sample.item("a")
        var duplicate = Sample.item("b")
        duplicate.id = item.id
        let repeated = duplicate
        #expect(throws: Problem.self) { try Sample.index([item, repeated]) }
        #expect(throws: Problem.self) { try Sample.index([item], parents: ["a": "a"]) }
        let index = try Sample.index([item])
        let day = try Sample.sunday()
        #expect(throws: Problem.self) {
            try index.page(selection: .folder("removed"), scope: .all, collapsed: [], now: day)
        }
        #expect(throws: Problem.self) {
            try index.page(selection: nil, scope: .all, collapsed: [], now: Date(timeIntervalSince1970: .nan))
        }
        for query in ["换\n行", String(repeating: "a", count: PlannerLayout.filterLimit + 1)] {
            #expect(throws: Problem.self) { try index.visibleNodes(collapsed: [], query: query) }
        }
    }

    @Test func validMaximumDepthAndTaskCountRemainTraversable() async throws {
        let count = PlanPolicy.maxDepth
        let folders = (1..<count).map { OmniCatalog.Folder(id: "f\($0)", name: "Folder\($0)", parentID: $0 == 1 ? nil : "f\($0 - 1)") }
        let project = OmniCatalog.Project(id: "one", name: "测试", folderID: folders.last?.id)
        let facet = PlanFacet(id: project.id, path: folders.map(\.name) + [project.name])
        let all = (0..<PlanPolicy.maxRemote).map { "t\($0)" }
        let rows = all.map { PlanItem(title: "分组", origin: .omniFocus, project: facet, remoteID: $0) }
        var parents = [String:String]()
        for i in all.indices where i % count != .zero { parents[all[i]] = all[i - 1] }
        let catalog = OmniCatalog(folders: folders, projects: [project], taskIDs: all, parents: parents)
        let index = try OmniProjectIndex(catalog: catalog, items: rows)
        let page = try index.page(selection: nil, scope: .all, collapsed: [], now: .now)
        #expect(page.rows.count == PlanPolicy.maxRemote)
        #expect(page.rows.map(\.depth).max() == count - 1)
        #expect(page.total == (PlanPolicy.maxRemote + count - 1) / count)
    }

    @Test func cancelledWorkNeverPublishesPartialResults() async throws {
        let index = try Sample.index([])
        let build = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Sample.index([])
        }
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.visibleNodes(collapsed: [], query: "")
        }
        let page = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.page(selection: nil, scope: .all, collapsed: [], now: .now)
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        await #expect(throws: CancellationError.self) { try await search.value }
        await #expect(throws: CancellationError.self) { try await page.value }
    }
}
