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

        static func outline(_ page: Index.Page) throws -> TaskBoardOutline {
            try page.hierarchy.outline(for: page.rows.map(\.item))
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

    @Test("客户按来源汇总目录内的本机与 Markdown 任务，保留原件、子任务层级和改期语义")
    func mixedFolder() throws {
        let day = try Sample.sunday(), now = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: 9, to: day))
        let folder = Index.Key.folder(Sample.customer.id)
        let parent = Sample.item(Sample.parentID, planned: day)
        let child = Sample.item(Sample.childID)
        let prior = PlanFacet(id: Sample.first.id, path: [Sample.other.name, Sample.first.name])
        let local = PlanItem(title: Sample.first.name, status: .doing, planned: day, due: day, project: prior)
        let done = PlanItem(title: Sample.empty.name, origin: .markdown, status: .done, planned: day,
                            completed: now, key: EntryKey(library: UUID(), document: UUID()), project: prior,
                            markdown: .init(line: 1, text: Sample.empty.name, heading: nil))
        let extra = PlanItem(title: Sample.other.name, extra: true, project: prior)
        let cancelled = PlanItem(title: Sample.root.name, status: .cancelled, planned: day, project: prior)
        let other = PlanItem(title: Sample.first.name, planned: day, project: Sample.sibling)
        let removed = PlanFacet(id: Sample.unused.id, path: Sample.project.path)
        let stale = PlanItem(title: Sample.first.name, planned: day, project: removed)
        let items = [local, parent, done, extra, child, cancelled, other, stale, PlanItem(title: Sample.parentID)]
        let catalog = Sample.catalog(items, parents: [Sample.childID: Sample.parentID])
        let standard = try Index(catalog: catalog, items: items)
        let original = try standard.page(selection: folder, scope: .all, collapsed: [], now: now)
        #expect(original.sources == .omni && original.rows.map(\.id) == [parent.id, child.id])
        let index = try Index(catalog: catalog, items: items, sources: .all)
        let all = try index.page(selection: folder, scope: .all, collapsed: [], now: now)
        #expect(all.sources == .all && all.rows.map(\.id) == [parent.id, child.id, local.id, done.id, extra.id])
        #expect(all.rows.map(\.depth) == [0, 1, 0, 0, 0])
        let inherited = try #require(all.rows.first { $0.id == child.id })
        let own = try #require(all.rows.first { $0.id == local.id })
        #expect(inherited.schedule?.inherited == true)
        #expect(own.schedule?.day == day && own.schedule?.inherited == false)
        #expect(own.item == local && own.projectPath == Sample.project.fullName)
        #expect(all.rows.dropFirst(2).allSatisfy { !$0.editable && !$0.canAddChild })
        #expect(all.total == 3 && all.finished == 1)
        #expect(all.progress?.map(\.total) == [3, 0] && all.progress?.map(\.finished) == [1, 0])
        // A local midnight represents the entire due date, unlike an external instant.
        let tomorrow = try WeekPolicy.decode(Sample.next)
        #expect(all.counts[.all] == 5 && all.counts[.pending] == 3 && all.counts[.overdue] == .zero)
        #expect(own.todayGroup == .dueToday && all.nextRefresh == tomorrow)
        let late = try index.page(selection: folder, scope: .overdue, collapsed: [], now: tomorrow)
        #expect(late.rows.map(\.id) == [local.id] && late.counts[.overdue] == 1)
        let todayIndex = try OmniTodayIndex(catalog: catalog, items: items)
        let selection = OmniTodayIndex.Filter(folderID: Sample.customer.id, sources: .all)
        let today = try todayIndex.page(now: now, filter: selection)
        #expect(today.rows(in: .dueToday).map(\.id) == [local.id] && today.nextRefresh == tomorrow)
        let nextDay = try todayIndex.page(now: tomorrow, filter: selection)
        #expect(nextDay.rows(in: .overdue).map(\.id) == [local.id])
        #expect(all.counts[.completed] == 1 && all.counts[.week] == 4 && all.counts[.cancelled] == 1)
        for scope in Index.Scope.folder {
            let page = try index.page(selection: folder, scope: scope, collapsed: [parent.id], now: now)
            #expect(page.total == all.total && page.finished == all.finished && page.counts == all.counts)
            let ids = page.rows.map(\.id)
            switch scope {
            case .all: #expect(ids == [parent.id, local.id, done.id, extra.id])
            case .pending: #expect(ids == [local.id, parent.id, child.id])
            case .overdue: #expect(ids.isEmpty)
            case .completed: #expect(ids == [done.id])
            case .week: #expect(ids == [parent.id, child.id, local.id, done.id])
            case .cancelled: #expect(ids == [cancelled.id])
            case .today: Issue.record("文件夹应使用今日待办范围。")
            }
        }
        let visible = try index.locateCreated(local.id, page: all, selection: folder, scope: .all,
                                              collapsed: [], now: now)
        #expect(visible == .visible)
        for selection: Index.Key? in [nil, .inbox, .project(Sample.first.id)] {
            let page = try index.page(selection: selection, scope: .all, collapsed: [], now: now)
            #expect(page.sources == .omni && page.rows.allSatisfy { $0.item.origin == .omniFocus })
        }
    }

    @Test("客户文件夹和下钻项目显示本机任务的未排期上级，不带入其他客户和来源")
    func filteredLocalHierarchy() throws {
        let due = try Sample.sunday(), today = try WeekPolicy.decode(Sample.next)
        let root = PlanItem(title: Sample.parentID, project: Sample.project)
        let child = PlanItem(title: Sample.childID, project: Sample.project, localParentID: root.id)
        let leaf = PlanItem(title: Sample.grandchildID, planned: today, due: due, project: Sample.project,
                            localParentID: child.id)
        let other = PlanItem(title: root.title, project: Sample.sibling)
        let outside = PlanItem(title: leaf.title, planned: today, project: Sample.sibling, localParentID: other.id)
        let items = [leaf, child, root, other, outside]
        let index = try Index(catalog: Sample.catalog(items), items: items, sources: .all)
        let folder = Sample.customer.id, project = Index.Key.project(Sample.first.id)
        let folded: Set<UUID> = [root.id, child.id]
        for scope in [Index.Scope.pending, .overdue, .today, .week] {
            let inFolder = scope == .pending || scope == .overdue
            let page = try index.page(selection: inFolder ? .folder(folder) : project, scope: scope,
                                      collapsed: folded, now: today, projectFolderID: inFolder ? nil : folder)
            #expect(page.rows.map(\.item) == [leaf])
            #expect(page.counts[scope] == 1 && page.total == 1 && page.finished == 0)
            let outline = try Sample.outline(page)
            #expect(outline.rows.map(\.id) == [root.id, child.id, leaf.id])
            #expect(outline.rows.map(\.depth) == [0, 1, 2])
            #expect(outline.rows.compactMap(\.title) == [root.title, child.title])
            #expect(outline.ancestors(of: leaf.id) == folded)
            #expect(page.hierarchy.parentTitle(of: outside.id) == nil)
            #expect(page.insertionPredecessor(in: scope) == nil)
        }
        let standard = try index.page(selection: project, scope: .today, collapsed: [], now: today)
        #expect(standard.rows.isEmpty && standard.hierarchy.isEmpty)
        let workbench = try index.page(selection: .folder(folder), scope: .all, collapsed: [], now: today)
        #expect(workbench.hierarchy.parentTitle(of: leaf.id) == child.title)
    }

    @Test("全部来源仅延续到同一客户下的项目，侧栏折叠与搜索不泄漏其他客户的本机计数")
    func mixedBranchAndProject() throws {
        let day = try Sample.sunday()
        let remote = Sample.item(Sample.parentID)
        let local = PlanItem(title: Sample.first.name, planned: day, project: Sample.project)
        let other = PlanItem(title: Sample.second.name, planned: day, project: Sample.sibling)
        let cancelled = PlanItem(title: Sample.empty.name, status: .cancelled, project: Sample.project)
        let items = [remote, local, other, cancelled]
        let catalog = Sample.catalog(items)
        let index = try Index(catalog: catalog, items: items, sources: .all)
        let folder = Sample.customer.id
        let project = Index.Key.project(Sample.first.id)
        let sidebar = try index.visibleNodes(collapsed: [], query: "", sourceFolderID: folder)
        #expect(sidebar.first { $0.id == .folder(folder) }?.count == 2)
        #expect(sidebar.first { $0.id == project }?.count == 2)
        #expect(sidebar.first { $0.id == .folder(Sample.root.id) }?.count == 1)
        #expect(sidebar.first { $0.id == .project(Sample.second.id) }?.count == 0)
        let search = try index.visibleNodes(collapsed: [.folder(folder)], query: Sample.first.name,
                                            sourceFolderID: Sample.root.id)
        #expect(search.first { $0.id == .folder(Sample.root.id) }?.count == 3)
        #expect(search.first { $0.id == .project(Sample.second.id) }?.count == 1)
        let mixed = try index.page(selection: project, scope: .all, collapsed: [], now: day, projectFolderID: folder)
        #expect(mixed.sources == .all && mixed.rows.map(\.id) == [remote.id, local.id])
        #expect(mixed.total == 2 && mixed.counts[.cancelled] == 1)
        let standard = try Index(catalog: catalog, items: items)
        let reset = try standard.page(selection: project, scope: .all, collapsed: [], now: day, projectFolderID: folder)
        #expect(reset.sources == .omni && reset.rows.map(\.id) == [remote.id] && reset.total == 1)
        for key in [Index.Key.project(Sample.second.id), .folder(folder), .inbox] {
            #expect(throws: Problem.self) {
                try index.page(selection: key, scope: .all, collapsed: [], now: day, projectFolderID: folder)
            }
        }
    }

    @Test("目录移动或删除后只认当前项目标识，旧路径、同名项目及本地重复 ID 均不可混入")
    func mixedDirectoryChanges() throws {
        let day = try Sample.sunday()
        let task = PlanItem(title: Sample.first.name, project: Sample.project)
        let replacement = OmniCatalog.Project(id: Sample.first.id, name: Sample.empty.name, folderID: Sample.other.id)
        let catalog = OmniCatalog(folders: [Sample.root, Sample.customer, Sample.other],
                                  projects: [replacement, Sample.second], taskIDs: [], parents: [:])
        let index = try Index(catalog: catalog, items: [task], sources: .all)
        let old = try index.page(selection: .folder(Sample.customer.id), scope: .all, collapsed: [], now: day)
        let current = try index.page(selection: .folder(Sample.other.id), scope: .all, collapsed: [], now: day)
        #expect(old.rows.isEmpty && old.progress?.isEmpty == true)
        #expect(current.rows.map(\.item) == [task] && current.progress?.map(\.total) == [1, 0])
        let path = [Sample.root.name, Sample.other.name, replacement.name].joined(separator: PlanPolicy.separator)
        #expect(current.rows.first?.projectPath == path)
        #expect(throws: Problem.self) {
            try index.page(selection: .project(Sample.first.id), scope: .all, collapsed: [], now: day,
                           projectFolderID: Sample.customer.id)
        }
        #expect(throws: Problem.self) { try Index(catalog: catalog, items: [task, task], sources: .all) }
        let malformed = PlanItem(title: Sample.first.name, origin: .markdown, project: Sample.project)
        #expect(throws: Problem.self) { try Index(catalog: catalog, items: [malformed], sources: .all) }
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

    @Test("文件夹今日待办按截止时间优先分组，同一任务只出现一次，保留单项目原有计划日筛选")
    func folderPendingMatchesTodayAndRollsOverAtDeadline() throws {
        let day = try Sample.sunday(), tomorrow = try WeekPolicy.decode(Sample.next)
        let now = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: 9, to: day))
        let after = now.addingTimeInterval(OmniTodayIndex.afterDeadline)
        let folder = Index.Key.folder(Sample.root.id)
        let parent = Sample.item(Sample.parentID, planned: day)
        let child = Sample.item(Sample.childID)
        var dueOnly = Sample.item("deadline")
        dueOnly.due = now
        var both = Sample.item("both", project: Sample.sibling, planned: day)
        both.due = day
        var next = Sample.item("later")
        next.due = tomorrow
        var done = Sample.item("done", status: .done, completed: day)
        done.due = day
        let old = Sample.item("previous", status: .done, completed: day.addingTimeInterval(-1))
        var cancelled = Sample.item("cancelled", status: .cancelled, planned: day)
        cancelled.due = day
        var missing = Sample.item("removed", planned: day)
        missing.missing = true
        let outside = PlanFacet(id: Sample.independent.id, path: [Sample.independent.name])
        let items = [parent, child, dueOnly, both, next, done, old, cancelled, missing,
                     Sample.item("other", project: outside, planned: day), Sample.item("inbox", project: nil, planned: day)]
        let catalog = Sample.catalog(items, parents: [Sample.childID: Sample.parentID])
        let index = try Index(catalog: catalog, items: items)
        let today = try OmniTodayIndex(catalog: catalog, items: items)
        let comparison = try today.page(now: now, filter: .init(folderID: Sample.root.id))
        let pending = try index.page(selection: folder, scope: .pending, collapsed: [parent.id], now: now)
        #expect(pending.rows.map(\.id) == [both.id, dueOnly.id, parent.id, child.id])
        #expect(pending.rows.compactMap(\.todayGroup) == [.overdue, .dueToday, .planned, .planned])
        #expect(pending.rows.allSatisfy { $0.depth == 0 && !$0.hasChildren })
        #expect(pending.rows.last?.schedule?.inherited == true)
        #expect(pending.counts[.pending] == comparison.pending && comparison.pending == 4)
        #expect(pending.counts[.completed] == comparison.completed && comparison.completed == 1)
        #expect(pending.counts[.overdue] == comparison.rows(in: .overdue).count)
        #expect(pending.counts[.week] == 3 && pending.counts[.cancelled] == 1)
        #expect(pending.nextRefresh == after && pending.nextRefresh == comparison.nextRefresh)
        let overdue = try index.page(selection: folder, scope: .overdue, collapsed: [], now: after)
        #expect(overdue.rows.map(\.id) == [both.id, dueOnly.id] && overdue.counts[.overdue] == 2)
        #expect(overdue.nextRefresh == tomorrow)
        let doneToday = try index.page(selection: folder, scope: .completed, collapsed: [], now: after)
        #expect(doneToday.rows.map(\.id) == [done.id])
        let single = try index.page(selection: .project(Sample.first.id), scope: .today, collapsed: [], now: now)
        #expect(single.rows.map(\.id) == [parent.id, child.id])
        #expect(single.progress == nil && single.scopes(selected: .today) == Index.Scope.standard)
        #expect(pending.scopes(selected: .pending) == Index.Scope.folder)
    }

    @Test("子文件夹按项目分别统计末级进度，包含空项目，切换分类与折叠不改变进度")
    func folderProgressKeepsProjectIdentityAndLeafDenominators() throws {
        let day = try Sample.sunday()
        let parent = Sample.item(Sample.parentID, status: .done, completed: day)
        let child = Sample.item(Sample.childID)
        let done = Sample.item("done", project: Sample.sibling, status: .done, completed: day)
        let extra = Sample.item("extra", project: Sample.sibling, extra: true)
        let cancelled = Sample.item("cancelled", status: .cancelled)
        let items = [parent, child, done, extra, cancelled]
        let catalog = Sample.catalog(items, parents: [Sample.childID: Sample.parentID])
        let index = try Index(catalog: catalog, items: items)
        let folders = try OmniFolderIndex(catalog: catalog)
        let expected = try folders.projectIDs(in: Sample.root.id)
        for scope in Index.Scope.folder {
            let page = try index.page(selection: .folder(Sample.root.id), scope: scope, collapsed: [parent.id], now: day)
            let progress = try #require(page.progress)
            #expect(Set(page.projectIDs) == expected)
            #expect(progress.map(\.id) == [Sample.first.id, Sample.empty.id, Sample.second.id])
            #expect(progress.map(\.total) == [1, 0, 1] && progress.map(\.finished) == [0, 0, 1])
            #expect(progress.first?.node.path == Sample.project.fullName && progress.last?.node.path == Sample.sibling.fullName)
            #expect(page.total == 2 && page.finished == 1)
            for project in progress {
                let standalone = try index.page(selection: project.node.id, scope: .all, collapsed: [], now: day)
                #expect(standalone.total == project.total && standalone.finished == project.finished)
            }
        }
        let empty = try index.page(selection: .folder(Sample.unused.id), scope: .all, collapsed: [], now: day)
        #expect(empty.progress?.isEmpty == true && empty.rows.isEmpty)
        #expect(empty.counts.values.allSatisfy { $0 == 0 })
        #expect(!empty.scopes(selected: .all).contains(.cancelled))

        // A replacement folder with the same displayed path must not take over
        // a customer's selection after a directory refresh.
        let replacement = OmniCatalog.Folder(id: "replacement", name: Sample.root.name, parentID: nil)
        let east = OmniCatalog.Folder(id: Sample.customer.id, name: Sample.customer.name, parentID: replacement.id)
        let west = OmniCatalog.Folder(id: Sample.other.id, name: Sample.other.name, parentID: replacement.id)
        let refreshed = OmniCatalog(folders: [replacement, east, west], projects: catalog.projects,
                                    taskIDs: catalog.taskIDs, parents: catalog.parents)
        let updated = try Index(catalog: refreshed, items: items)
        #expect(throws: Problem.self) {
            try updated.page(selection: .folder(Sample.root.id), scope: .pending, collapsed: [], now: day)
        }
        let reselected = try updated.page(selection: .folder(replacement.id), scope: .completed, collapsed: [], now: day)
        #expect(reselected.counts[.completed] == 2 && reselected.progress?.count == 3)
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

    @Test("收件箱只分拣命中日期且能编辑的任务，补出的父标题不参与分拣或新建定位")
    func filteredInboxHierarchy() throws {
        let day = try Sample.sunday()
        let root = Sample.item(Sample.parentID, project: nil)
        let child = Sample.item(Sample.childID, project: nil, planned: day)
        let leaf = Sample.item(Sample.grandchildID, project: nil, planned: day)
        let index = try Sample.inbox([root, child, leaf], parents: [
            Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID
        ], protected: [Sample.grandchildID])
        let page = try index.page(selection: .inbox, scope: .today, collapsed: [root.id], now: day)
        #expect(page.rows.map(\.id) == [child.id, leaf.id])
        #expect(page.rows.filter(\.editable).map(\.id) == [child.id])
        #expect(page.rows.map(\.canAddChild) == [true, false])
        let outline = try Sample.outline(page)
        #expect(outline.rows.map(\.id) == [root.id, child.id, leaf.id])
        #expect(outline.rows.map(\.depth) == [0, 1, 2])
        #expect(outline.rows.compactMap(\.title) == [root.title])
        #expect(outline.visible(collapsed: [child.id]).map(\.id) == [root.id, child.id])
        #expect(try index.locateCreated(root.id, page: page, selection: .inbox, scope: .today,
                                        collapsed: [root.id], now: day) == .outside)
        #expect(try index.locateCreated(child.id, page: page, selection: .inbox, scope: .today,
                                        collapsed: [root.id], now: day) == .visible)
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
        let outline = try Sample.outline(completed)
        #expect(outline.rows.map(\.id) == [parent.id, child.id, leaf.id, extra.id])
        #expect(outline.rows.compactMap(\.title) == [parent.title, child.title])
        #expect(completed.total == page.total && completed.finished == page.finished)
        let expectedIDs = [parent.id, child.id, leaf.id, extra.id]
        #expect(page.projectItems.map(\.id) == expectedIDs)
        let projectFolded = try index.page(selection: .project(Sample.first.id), scope: .all,
                                           collapsed: [parent.id], now: day)
        #expect(projectFolded.rows.map(\.id) == [parent.id, extra.id])
        #expect(projectFolded.projectItems.map(\.id) == expectedIDs)
        #expect(projectFolded.total == page.total && projectFolded.finished == page.finished)
        let projectCompleted = try index.page(selection: .project(Sample.first.id), scope: .completed,
                                              collapsed: [parent.id, child.id], now: day)
        #expect(projectCompleted.rows.map(\.id) == [leaf.id, extra.id])
        #expect(projectCompleted.projectItems.map(\.id) == expectedIDs)
        let projectToday = try index.page(selection: .project(Sample.first.id), scope: .today,
                                          collapsed: [], now: day)
        #expect(projectToday.projectItems.map(\.id) == expectedIDs)
        let projectWeek = try index.page(selection: .project(Sample.first.id), scope: .week,
                                         collapsed: [], now: day)
        #expect(projectWeek.projectItems.map(\.id) == expectedIDs)
        let projectCancelled = try index.page(selection: .project(Sample.first.id), scope: .cancelled,
                                              collapsed: [], now: day)
        #expect(projectCancelled.projectItems.isEmpty)
        #expect(folded.projectItems.isEmpty)
        #expect(completed.projectItems.isEmpty)
        for node in index.nodes {
            switch node.id {
            case .inbox, .folder:
                let other = try index.page(selection: node.id, scope: .all, collapsed: [], now: day)
                #expect(other.projectItems.isEmpty)
            case .project(let id) where id != Sample.first.id:
                let other = try index.page(selection: node.id, scope: .all, collapsed: [], now: day)
                #expect(other.projectItems.isEmpty)
            case .project:
                break
            }
        }
    }

    @Test("今日完成保留历史实例内部的父子关系，禁止补回当前重复任务")
    func filteredHistoricalHierarchy() throws {
        let day = try Sample.sunday()
        let current = Sample.item(Sample.parentID)
        let past = Sample.item(Sample.childID, status: .done, completed: day)
        let leaf = Sample.item(Sample.grandchildID, status: .done, completed: day)
        let items = [current, past, leaf]
        var catalog = Sample.catalog(items, parents: [
            Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID
        ])
        catalog.tags = []
        catalog.displayOnly = []
        catalog.plannedDates = [:]
        catalog.completionStates = [
            Sample.parentID: .init(repeating: true, past: false, modified: nil),
            Sample.childID: .init(repeating: false, past: true, modified: nil),
            Sample.grandchildID: .init(repeating: false, past: false, modified: nil)
        ]
        let index = try Index(catalog: catalog, items: items)
        let page = try index.page(selection: .folder(Sample.customer.id), scope: .completed,
                                  collapsed: [current.id], now: day)
        let outline = try Sample.outline(page)
        #expect(outline.rows.map(\.id) == [past.id, leaf.id])
        #expect(outline.rows.map(\.depth) == [0, 1])
        #expect(outline.rows.allSatisfy { $0.title == nil })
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
        let outline = try Sample.outline(following)
        #expect(outline.rows.map(\.id) == [parent.id, own.id])
        #expect(outline.rows.compactMap(\.title) == [parent.title])
    }

    @Test("周计划按最先命中的子任务排列分支，晚于子任务的实际父行仅出现一次")
    func chronologicalBranches() throws {
        let monday = try WeekPolicy.decode(Sample.monday), sunday = try Sample.sunday()
        let parent = Sample.item(Sample.parentID, planned: sunday)
        let child = Sample.item(Sample.childID, planned: monday)
        let other = Sample.item(Sample.empty.id, planned: monday)
        let index = try Sample.index([parent, child, other], parents: [Sample.childID: Sample.parentID])
        let page = try index.page(selection: .project(Sample.first.id), scope: .week,
                                  collapsed: [parent.id], now: sunday)
        #expect(page.rows.map(\.id) == [child.id, other.id, parent.id])
        let outline = try Sample.outline(page)
        #expect(outline.rows.map(\.id) == [parent.id, child.id, other.id])
        #expect(page.insertionPredecessor(in: .week) == other)
        #expect(outline.rows.map(\.depth) == [0, 1, 0])
        #expect(outline.rows.allSatisfy { $0.title == nil })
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
                let outline = try Sample.outline(page)
                #expect(outline.rows.map(\.depth) == [0, 1])
                #expect(outline.rows.allSatisfy { $0.title == nil })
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
        let completed = try index.page(selection: nil, scope: .completed, collapsed: [], now: day)
        let cancelled = try index.page(selection: nil, scope: .cancelled, collapsed: [], now: day)
        #expect(try Sample.outline(completed).rows.map(\.id) == [grandchild.id])
        #expect(try Sample.outline(cancelled).rows.map(\.id) == [child.id])
        let collapsed = try index.page(selection: nil, scope: .all, collapsed: [parent.id], now: day)
        #expect(collapsed.rows.map(\.id) == [parent.id] && collapsed.counts == page.counts)
        let onlyChild = try Sample.index([parent, child], parents: [Sample.childID: Sample.parentID])
        let remaining = try onlyChild.page(selection: nil, scope: .all, collapsed: [], now: day)
        #expect(remaining.rows.map(\.id) == [parent.id] && remaining.rows.first?.hasChildren == false)
        #expect(remaining.total == 1 && remaining.finished == 0)
    }

    @Test("新建子任务仅展开所选文件夹下必要的上级，保留其他折叠分支")
    func locateCreatedInFoldedProject() throws {
        let day = try Sample.sunday()
        let root = Sample.item(Sample.parentID), child = Sample.item(Sample.childID)
        let created = Sample.item(Sample.grandchildID)
        let other = Sample.item(Sample.second.id), nested = Sample.item(Sample.empty.id)
        let index = try Sample.index([root, other, nested, child, created], parents: [
            Sample.childID: Sample.parentID, Sample.grandchildID: Sample.childID, Sample.empty.id: Sample.second.id
        ])
        let folder = Index.Key.folder(Sample.customer.id)
        let collapsed: Set<UUID> = [root.id, child.id, other.id]
        let before = try index.page(selection: folder, scope: .all, collapsed: collapsed, now: day)
        let result = try index.locateCreated(created.id, page: before, selection: folder, scope: .all,
                                             collapsed: collapsed, now: day)
        #expect(result == .expand([other.id]))
        let after = try index.page(selection: folder, scope: .all, collapsed: [other.id], now: day)
        #expect(after.rows.map(\.id) == [root.id, child.id, created.id, other.id])
        #expect(try index.locateCreated(created.id, page: after, selection: folder, scope: .all,
                                        collapsed: [other.id], now: day) == .visible)
    }

    @Test("新建后的定位不扩大项目、客户、收件箱或日期范围")
    func locateCreatedOutsideScope() throws {
        let day = try Sample.sunday()
        let created = Sample.item(Sample.childID)
        let inbox = Sample.item(Sample.parentID, project: nil)
        let index = try Sample.index([created, inbox])
        let collapsed: Set<UUID> = [inbox.id]
        func locate(_ id: UUID, _ selection: Index.Key?, _ scope: Index.Scope) throws -> Index.CreationLocation {
            let page = try index.page(selection: selection, scope: scope, collapsed: collapsed, now: day)
            return try index.locateCreated(id, page: page, selection: selection, scope: scope,
                                           collapsed: collapsed, now: day)
        }
        #expect(try locate(created.id, .folder(Sample.customer.id), .all) == .visible)
        #expect(try locate(created.id, .folder(Sample.customer.id), .pending) == .outside)
        #expect(try locate(created.id, .folder(Sample.other.id), .all) == .outside)
        #expect(try locate(created.id, .project(Sample.empty.id), .all) == .outside)
        #expect(try locate(created.id, .project(Sample.first.id), .week) == .outside)
        #expect(try locate(inbox.id, nil, .all) == .outside)
        #expect(try locate(inbox.id, .inbox, .all) == .visible)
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
        let folder = try #require(folders.first)
        let overview = try index.page(selection: .folder(folder.id), scope: .pending, collapsed: [], now: .now)
        #expect(overview.rows.isEmpty && overview.counts[.all] == page.rows.count)
        #expect(overview.progress?.first?.total == page.total)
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
