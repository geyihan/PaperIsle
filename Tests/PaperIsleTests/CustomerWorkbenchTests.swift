import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct CustomerWorkbenchTests {
    private enum Sample {
        static let monday = "2026-12-28", nextMonday = "2027-01-04"
        static let tick = OmniTodayIndex.afterDeadline
        static let hour = 10
        static let root = OmniCatalog.Folder(id: "root", name: "工作", parentID: nil)
        static let east = OmniCatalog.Folder(id: "east", name: "东区", parentID: root.id)
        static let west = OmniCatalog.Folder(id: "west", name: "西区", parentID: root.id)
        static let empty = OmniCatalog.Folder(id: "unused", name: "备选", parentID: nil)
        static let first = OmniCatalog.Project(id: "first", name: "接口", folderID: east.id)
        static let twin = OmniCatalog.Project(id: "twin", name: first.name, folderID: east.id)
        static let numbered = OmniCatalog.Project(id: "numbered", name: "接口（1）", folderID: east.id)
        static let other = OmniCatalog.Project(id: "other", name: first.name, folderID: west.id)
        static let direct = OmniCatalog.Project(id: "direct", name: "API 规划", folderID: root.id)
        static let folders = [east, west, root, empty]
        static let projects = [first, twin, numbered, other, direct]
        static let project = PlanFacet(id: first.id, path: [root.name, east.name, first.name])
        static let second = PlanFacet(id: twin.id, path: project.path)
        static let sibling = PlanFacet(id: other.id, path: [root.name, west.name, other.name])
        static let parent = "parent", child = "child", oldName = "旧目录", privateNote = "内部备注"
        static let projectPrefix = "项目", taskPrefix = "task_", projectIDPrefix = "project_"

        static func item(_ id: String, project: PlanFacet? = project, status: PlanStatus = .todo,
                         planned: Date? = nil, completed: Date? = nil, due: Date? = nil,
                         extra: Bool = false) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: planned, completed: completed,
                     due: due, extra: extra, project: project, remoteID: id)
        }

        static func index(_ items: [PlanItem], parents: [String: String] = [:], sources: CustomerSources = .omni,
                          workScope: PlanWorkScope = .init()) throws -> OmniProjectIndex {
            let catalog = OmniCatalog(folders: folders, projects: projects,
                                      taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents)
            return try OmniProjectIndex(catalog: catalog, items: items.reversed(), sources: sources, workScope: workScope)
        }
    }

    @Test("待办以文件夹今日待办为前缀，继承计划与同一时刻的目录顺序不变")
    func pendingOrderAndDeadlineRefresh() throws {
        let monday = try WeekPolicy.decode(Sample.monday), later = try WeekPolicy.decode(Sample.nextMonday)
        let now = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: Sample.hour, to: monday))
        let tomorrow = PlanFilter(scope: .day, focus: now).interval.end
        let parent = Sample.item(Sample.parent, planned: monday), child = Sample.item(Sample.child)
        let late = Sample.item("late", due: now.addingTimeInterval(-Sample.tick))
        let due = Sample.item("deadline", due: now)
        let equal = Sample.item("equal", planned: monday, due: now)
        let today = Sample.item("today", status: .doing, due: now.addingTimeInterval(Sample.tick))
        let last = Sample.item("unscheduled"), future = Sample.item("future", planned: later)
        let soon = Sample.item("soon", due: tomorrow), prior = Sample.item("prior", planned: monday.addingTimeInterval(-Sample.tick))
        let extra = Sample.item("extra", extra: true)
        let index = try Sample.index([last, parent, child, future, today, due, soon, late, extra, equal, prior],
                                     parents: [Sample.child: Sample.parent])
        let folder = OmniProjectIndex.Key.folder(Sample.east.id)
        let page = try index.page(selection: folder, scope: .pending, collapsed: [], now: now)
        let board = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: now)
        #expect(board.folderID == Sample.east.id && board.sources == .omni)
        #expect(board.today == 6 && board.overdue == 1)
        #expect(board.pending.prefix(board.today).map(\.id) == page.rows.map(\.id))
        #expect(board.pending.map(\.id) == [late, due, equal, today, parent, child, prior, soon, future, last, extra].map(\.id))
        #expect(board.pending.first { $0.id == child.id }?.schedule?.inherited == true)
        #expect(board.nextRefresh == now.addingTimeInterval(Sample.tick))
        let refreshed = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: board.nextRefresh)
        #expect(refreshed.overdue == 3 && refreshed.today == board.today)
        #expect(refreshed.nextRefresh == board.nextRefresh.addingTimeInterval(Sample.tick))
        let project = try #require(board.projects.first)
        #expect(project.total == 9 && project.finished == 0)
        #expect(project.pending == board.pending.count && project.delivered == 0)
    }

    @Test("交付以实际完成时间倒序，跨年按当地周一重置，未来时间到达前不计入")
    func actualCompletionAndWeekBoundary() throws {
        let start = try WeekPolicy.decode(Sample.monday), next = try WeekPolicy.decode(Sample.nextMonday)
        let now = next.addingTimeInterval(-Sample.tick)
        let previous = Sample.item("previous", status: .done, planned: start, completed: start.addingTimeInterval(-Sample.tick))
        let monday = Sample.item("monday", status: .done, completed: start)
        let last = Sample.item("last", status: .done, completed: now)
        let extra = Sample.item("extra", status: .done, completed: now, extra: true)
        let nextWeek = Sample.item("nextWeek", status: .done, completed: next)
        let later = Sample.item("later", status: .done, completed: next.addingTimeInterval(Sample.tick))
        let unknown = Sample.item("unknown", status: .done, planned: start)
        var missing = Sample.item("missing", status: .done, completed: now)
        missing.missing = true
        let index = try Sample.index([unknown, previous, monday, nextWeek, last, extra, missing, later],
                                     parents: ["monday": "last"])
        let board = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: now)
        #expect(board.pending.isEmpty && board.today == 0 && board.overdue == 0)
        #expect(board.deliveries.map(\.id) == [last.id, extra.id, monday.id, previous.id])
        #expect(board.thisWeek == 3 && board.nextRefresh == next)
        #expect(try board.results(.thisWeek, query: "").map(\.id) == [last.id, extra.id, monday.id])
        #expect(try board.results(.thisWeek, query: previous.title).isEmpty)
        #expect(try board.results(.deliveries, query: previous.title).map(\.id) == [previous.id])
        let project = try #require(board.projects.first)
        #expect(project.total == 5 && project.finished == 5 && project.delivered == 4)
        let reset = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: next)
        #expect(reset.thisWeek == 1 && reset.deliveries.first?.id == nextWeek.id)
        #expect(reset.nextRefresh == later.completed)
        let arrived = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: reset.nextRefresh)
        #expect(try arrived.results(.thisWeek, query: Sample.east.name).map(\.id) == [later.id, nextWeek.id])
    }

    @Test("混合来源按当前项目标识归属，同名项目保留独立进度，搜索只匹配可见字段")
    func mixedSourcesAndDuplicatePaths() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let stale = PlanFacet(id: Sample.first.id, path: [Sample.oldName])
        let local = PlanItem(title: "API 核对", status: .doing, planned: now, project: stale, note: Sample.privateNote)
        let markdown = PlanItem(title: "文档", origin: .markdown, status: .done, completed: now,
                                key: EntryKey(library: UUID(), document: UUID()), project: Sample.second,
                                markdown: .init(line: 1, text: Sample.privateNote, heading: nil))
        let remote = Sample.item("remote"), outside = Sample.item("outside", project: Sample.sibling)
        let missingProject = PlanFacet(id: "missing", path: Sample.project.path)
        let tasks = [local, markdown, remote, outside, Sample.item("inbox", project: nil),
                     Sample.item("cancelled", status: .cancelled, due: now),
                     PlanItem(title: "旧项目", project: missingProject), PlanItem(title: "未分配")]
        let omni = try CustomerWorkbench(index: Sample.index(tasks), folderID: Sample.east.id, now: now)
        #expect(omni.pending.map(\.id) == [remote.id] && omni.deliveries.isEmpty)
        let board = try CustomerWorkbench(index: Sample.index(tasks, sources: .all), folderID: Sample.east.id, now: now)
        #expect(board.sources == .all && board.pending.map(\.item) == [local, remote])
        #expect(board.today == 1 && board.deliveries.map(\.item) == [markdown])
        #expect(board.projects.map(\.id) == [Sample.first.id, Sample.twin.id, Sample.numbered.id])
        #expect(board.projects.map(\.total) == [2, 1, 0] && board.projects.map(\.finished) == [0, 1, 0])
        #expect(board.projects.map(\.pending) == [2, 0, 0] && board.projects.map(\.delivered) == [0, 1, 0])
        #expect(Set(board.projects.map(\.path)).count == board.projects.count)
        let first = try #require(board.pending.first), second = try #require(board.deliveries.first)
        let path = board.path(for: first), other = board.path(for: second)
        #expect(path.hasPrefix(Sample.project.fullName) && path != other)
        #expect(try board.matchingProjects(query: path).map(\.id) == [Sample.first.id])
        #expect(try board.matchingProjects(query: Sample.first.name).count == board.projects.count)
        #expect(try board.results(.pending, query: path).map(\.item) == [local, remote])
        #expect(try board.results(.pending, query: " api ").map(\.id) == [local.id])
        #expect(try board.results(.deliveries, query: other).map(\.id) == [markdown.id])
        for term in [Sample.oldName, Sample.privateNote, Sample.first.id, local.id.uuidString, Sample.west.name] {
            #expect(try board.matchingProjects(query: term).isEmpty)
            for section in CustomerWorkbench.Section.allCases {
                #expect(try board.results(section, query: term).isEmpty)
            }
        }
    }

    @Test("目录移动按当前路径展示和搜索，不改写本地原件，保留空目录与空项目")
    func movedProjectAndEmptyFolders() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let local = PlanItem(title: "发布", project: Sample.project)
        let moved = OmniCatalog.Project(id: Sample.first.id, name: Sample.direct.name, folderID: Sample.west.id)
        let catalog = OmniCatalog(folders: Sample.folders, projects: [moved, Sample.other], taskIDs: [], parents: [:])
        let index = try OmniProjectIndex(catalog: catalog, items: [local], sources: .all)
        for folder in [Sample.east, Sample.empty] {
            let empty = try CustomerWorkbench(index: index, folderID: folder.id, now: now)
            #expect(empty.pending.isEmpty && empty.deliveries.isEmpty && empty.projects.isEmpty)
            #expect(empty.nextRefresh == PlanFilter(scope: .day, focus: now).interval.end)
        }
        let board = try CustomerWorkbench(index: index, folderID: Sample.root.id, now: now)
        let row = try #require(board.pending.first)
        let path = [Sample.root.name, Sample.west.name, moved.name].joined(separator: PlanPolicy.separator)
        #expect(row.item == local && board.path(for: row) == path)
        #expect(board.projects.map(\.total) == [1, 0])
        #expect(try board.matchingProjects(query: " api ").map(\.id) == [moved.id])
        #expect(try board.matchingProjects(query: Sample.west.name).map(\.id) == [moved.id, Sample.other.id])
        #expect(try board.matchingProjects(query: Sample.other.name).map(\.id) == [Sample.other.id])
        #expect(try board.results(.pending, query: path).map(\.id) == [local.id])
        #expect(try board.results(.pending, query: Sample.east.name).isEmpty)
    }

    @Test("工作范围限制祖先汇总，排除整个分支与单独项目，失效目录不扩大选择")
    func workScope() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let kept = Sample.item("kept", planned: now)
        let done = PlanItem(title: "本地已交付", status: .done, completed: now, project: Sample.second)
        let direct = PlanFacet(id: Sample.direct.id, path: [Sample.root.name, Sample.direct.name])
        let items = [kept, done, Sample.item("excluded", project: Sample.second), Sample.item("direct", project: direct),
                     Sample.item("other", project: Sample.sibling, status: .done, completed: now)]
        let rules = PlanWorkScope(includedFolders: [Sample.east.id], excludedFolders: [Sample.west.id],
                                  excludedProjects: [Sample.twin.id])
        let index = try Sample.index(items, sources: .all, workScope: rules)
        let board = try CustomerWorkbench(index: index, folderID: Sample.root.id, now: now)
        #expect(board.projects.map(\.id) == [Sample.first.id, Sample.numbered.id])
        #expect(board.pending.map(\.id) == [kept.id] && board.deliveries.isEmpty)
        #expect(board.today == 1 && board.thisWeek == 0)
        #expect(throws: Problem.self) { try CustomerWorkbench(index: index, folderID: Sample.west.id, now: now) }
        let exclude = PlanWorkScope(excludedFolders: [Sample.east.id])
        let restricted = try Sample.index(items, sources: .all, workScope: exclude)
        let parent = try CustomerWorkbench(index: restricted, folderID: Sample.root.id, now: now)
        #expect(parent.projects.map(\.id) == [Sample.other.id, Sample.direct.id])
        #expect(parent.today == 0 && parent.thisWeek == 1)
        #expect(throws: Problem.self) { try CustomerWorkbench(index: restricted, folderID: Sample.east.id, now: now) }
    }

    @Test("相对路径去掉当前客户及上级，保留名称内的分隔符、子文件夹和同名序号")
    func componentPathsAndOrdinals() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        func path(_ parts: String...) -> String { parts.joined(separator: PlanPolicy.separator) }
        let root = OmniCatalog.Folder(id: Sample.root.id, name: path("归档", "工作"), parentID: nil)
        let customer = OmniCatalog.Folder(id: Sample.east.id, name: path("东区", "团队"), parentID: root.id)
        let nested = OmniCatalog.Folder(id: Sample.west.id, name: path("准备", "上线"), parentID: customer.id)
        let direct = OmniCatalog.Project(id: Sample.direct.id, name: path("文档", "评审"), folderID: customer.id)
        let nestedProjects = [Sample.first, Sample.twin, Sample.numbered].map {
            OmniCatalog.Project(id: $0.id, name: $0.name, folderID: nested.id)
        }
        let catalog = OmniCatalog(folders: [root, customer, nested], projects: [direct] + nestedProjects,
                                  taskIDs: [], parents: [:])
        let index = try OmniProjectIndex(catalog: catalog, items: [])
        let board = try CustomerWorkbench(index: index, folderID: customer.id, now: now)
        let names = [Sample.first.name + "（2）", Sample.twin.name + "（3）", Sample.numbered.name]
        let relative = names.map { path(nested.name, $0) } + [direct.name]
        #expect(board.projects.map(\.relativePath) == relative)
        #expect(board.projects.map(\.path) == relative.map { path(root.name, customer.name, $0) })
        #expect(try board.matchingProjects(query: root.name).count == board.projects.count)
        let child = try CustomerWorkbench(index: index, folderID: nested.id, now: now)
        #expect(child.projects.map(\.relativePath) == names)
        #expect(child.projects.map(\.path) == board.projects.dropLast().map(\.path))
    }

    @Test("一次载入返回完整未折叠大纲和独立排序的工作台，项目切片不要求从零开始")
    func completePageAndBoard() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let parent = Sample.item(Sample.parent, project: Sample.sibling)
        let child = Sample.item(Sample.child, project: Sample.sibling, due: now)
        let done = PlanItem(title: Sample.direct.name, status: .done, completed: now, project: Sample.sibling)
        let cancelled = Sample.item("cancelled", project: Sample.sibling, status: .cancelled)
        let index = try Sample.index([parent, child, done, cancelled], parents: [Sample.child: Sample.parent], sources: .all)
        let folder = OmniProjectIndex.Key.folder(Sample.west.id)
        let folded = try index.page(selection: folder, scope: .all, collapsed: [parent.id], now: now)
        #expect(folded.rows.map(\.id) == [parent.id, done.id])
        let loaded = try CustomerWorkbench.load(index: index, folderID: Sample.west.id, now: now)
        let page = loaded.page, board = loaded.board
        #expect(page.sources == .all && board.sources == page.sources)
        #expect(page.rows.map(\.id) == [parent.id, child.id, done.id] && page.rows.map(\.depth) == [0, 1, 0])
        #expect(page.hasCancelled && page.projectIDs == board.projects.map(\.id))
        #expect(page.total == 2 && page.finished == 1 && board.today == page.counts[.pending])
        #expect(board.pending.map(\.id) == [child.id, parent.id] && board.deliveries.map(\.id) == [done.id])
        #expect(board.nextRefresh == page.nextRefresh && board.projects.first?.relativePath == Sample.other.name)
        let progress = try #require(page.progress)
        #expect(progress.startIndex > .zero)
        #expect(throws: Problem.self) { try page.relativePath(forProjectAt: .zero) }
        #expect(throws: Problem.self) { try page.relativePath(forProjectAt: progress.endIndex) }
        let rebuilt = try CustomerWorkbench(index: index, folderID: Sample.west.id, now: now)
        #expect(board.id != rebuilt.id && board.pending.map(\.id) == rebuilt.pending.map(\.id))
        let empty = try CustomerWorkbench.load(index: index, folderID: Sample.empty.id, now: now)
        #expect(empty.page.progress?.isEmpty == true && empty.board.projects.isEmpty)
        #expect(throws: Problem.self) { try CustomerWorkbench.load(index: index, folderID: Sample.first.id, now: now) }
    }

    @Test("满载目录和远端任务仍可按完整项目路径、标题及本周交付搜索到尾项")
    func fullSnapshotSearch() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let count = min(OmniCatalog.maxProjects, PlanPolicy.maxRemote)
        var projects = [OmniCatalog.Project](), items = [PlanItem]()
        for offset in Int.zero..<count {
            let position = String(offset)
            let project = OmniCatalog.Project(id: Sample.projectIDPrefix + position, name: Sample.projectPrefix + position,
                                              folderID: Sample.root.id)
            let facet = PlanFacet(id: project.id, path: [Sample.root.name, project.name])
            let done = !(count - offset).isMultiple(of: 2)
            projects.append(project)
            items.append(Sample.item(Sample.taskPrefix + position, project: facet, status: done ? .done : .todo,
                                     planned: now, completed: done ? now : nil))
        }
        let catalog = OmniCatalog(folders: [Sample.root], projects: projects, taskIDs: items.compactMap(\.remoteID), parents: [:])
        let index = try OmniProjectIndex(catalog: catalog, items: items)
        let loaded = try CustomerWorkbench.load(index: index, folderID: Sample.root.id, now: now)
        let board = loaded.board, last = try #require(items.last), path = try #require(last.project)
        #expect(loaded.page.rows.count == count && board.projects.count == count)
        #expect(board.today == board.pending.count && board.thisWeek == board.deliveries.count)
        #expect(board.today + board.thisWeek == count)
        #expect(try board.matchingProjects(query: path.fullName).map(\.id) == [path.id])
        #expect(try board.results(.pending, query: Sample.root.name).count == board.pending.count)
        #expect(try board.results(.deliveries, query: last.title.uppercased()).map(\.id) == [last.id])
        #expect(try board.results(.thisWeek, query: path.fullName).map(\.id) == [last.id])
    }

    @Test("拒绝无效目录、日期、超限输入或重复记录，空查询不改变顺序")
    func rejectsInvalidInput() throws {
        let now = try WeekPolicy.decode(Sample.monday)
        let item = PlanItem(title: Sample.direct.name, project: Sample.project)
        let index = try Sample.index([item], sources: .all)
        for id in ["", " ", "/", "unknown", Sample.first.id, String(repeating: "a", count: TaskLinkPolicy.maxID + 1)] {
            #expect(throws: Problem.self) { try CustomerWorkbench(index: index, folderID: id, now: now) }
        }
        for date in [Date(timeIntervalSince1970: .nan), PlanPolicy.latest.addingTimeInterval(Sample.tick)] {
            #expect(throws: Problem.self) { try CustomerWorkbench(index: index, folderID: Sample.root.id, now: date) }
        }
        let board = try CustomerWorkbench(index: index, folderID: Sample.east.id, now: now)
        #expect(try board.matchingProjects(query: " ").map(\.id) == board.projects.map(\.id))
        #expect(try board.results(.pending, query: " ").map(\.id) == [item.id])
        let limit = String(repeating: "字", count: PlannerLayout.filterLimit)
        #expect(try board.matchingProjects(query: limit).isEmpty)
        #expect(try board.results(.pending, query: limit).isEmpty)
        for query in ["\u{0}", "两\n行", limit + "字"] {
            #expect(throws: Problem.self) { try board.matchingProjects(query: query) }
            for section in CustomerWorkbench.Section.allCases {
                #expect(throws: Problem.self) { try board.results(section, query: query) }
            }
        }
        let oversize = Array(repeating: item, count: PlanPolicy.maxItems + 1)
        #expect(throws: Problem.self) { try Sample.index(oversize, sources: .all) }
        #expect(throws: Problem.self) { try Sample.index([item, item], sources: .all) }
    }

    @Test("已取消的构建及搜索不会返回旧数据，即使目录为空")
    func cancellation() async throws {
        let index = try Sample.index([]), now = try WeekPolicy.decode(Sample.monday)
        let board = try CustomerWorkbench(index: index, folderID: Sample.empty.id, now: now)
        let build = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CustomerWorkbench(index: index, folderID: Sample.empty.id, now: now)
        }
        let projects = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try board.matchingProjects(query: "")
        }
        let tasks = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try board.results(.thisWeek, query: "")
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        await #expect(throws: CancellationError.self) { try await projects.value }
        await #expect(throws: CancellationError.self) { try await tasks.value }
    }
}
