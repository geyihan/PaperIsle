import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("实际完成工作周报取数")
struct WorkWeekTests {
    private enum Sample {
        static let first = "2026-12-28"
        static let step: TimeInterval = 1
        static let invalidDate = Date(timeIntervalSinceReferenceDate: .nan)
        static let branch = OmniCatalog.Folder(id: "folderA", name: "书屋", parentID: nil)
        static let twin = OmniCatalog.Folder(id: "folderB", name: branch.name, parentID: nil)
        static let nested = OmniCatalog.Folder(id: "nested", name: "东区", parentID: branch.id)
        static let vacant = OmniCatalog.Folder(id: "vacant", name: "未启用", parentID: nil)
        static let other = OmniCatalog.Folder(id: "other", name: "其他工作", parentID: nil)
        static let north = OmniCatalog.Project(id: "projectA", name: "书展", folderID: branch.id)
        static let south = OmniCatalog.Project(id: "projectB", name: north.name, folderID: twin.id)
        static let east = OmniCatalog.Project(id: "projectC", name: "宣传", folderID: nested.id)
        static let root = OmniCatalog.Project(id: "projectD", name: OmniSyncUI.inbox, folderID: nil)
        static let reserved = OmniCatalog.Project(id: "projectE", name: "书展（1）", folderID: other.id)
        static let a = PlanFacet(id: north.id, path: [branch.name, north.name])
        static let b = PlanFacet(id: south.id, path: [twin.name, south.name])
        static let c = PlanFacet(id: east.id, path: [branch.name, nested.name, east.name])
        static let d = PlanFacet(id: root.id, path: [root.name])
        static let e = PlanFacet(id: reserved.id, path: [other.name, reserved.name])
        static let tag = PlanFacet(id: "tagX", path: ["重点"])
        static let parent = "parent", query = "父项关键词"
        static let customer = OmniTodayIndex.Filter(folderID: branch.id, sources: .all)

        static func item(_ id: String, _ status: PlanStatus = .todo, planned: Date? = nil,
                         completed: Date? = nil, due: Date? = nil, project: PlanFacet? = nil,
                         tags: [PlanFacet] = [], missing: Bool = false) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: planned,
                     completed: completed, due: due, project: project, tags: tags, remoteID: id, missing: missing)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            let ids = items.filter { $0.origin == .omniFocus && !$0.missing }.compactMap(\.remoteID)
            return OmniCatalog(folders: [branch, twin, nested, vacant, other],
                               projects: [north, south, east, root, reserved], taskIDs: ids, parents: parents,
                               tags: [tag], plannedDates: [:], displayOnly: [])
        }
    }

    private typealias S = Sample
    private let start: Date
    private let end: Date
    private let following: Date

    init() throws {
        let monday = try WeekPolicy.decode(S.first)
        let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        start = monday
        end = next
        following = try #require(WeekPolicy.shift(next, by: WeekPolicy.next))
    }

    private func report(_ items: [PlanItem], catalog: OmniCatalog? = nil, filter: OmniTodayIndex.Filter = .init(),
                        week: Date? = nil, now: Date? = nil) throws -> WorkWeek {
        try WorkWeek.make(items: items, catalog: catalog ?? S.catalog(items), filter: filter,
                          start: week ?? start, now: now ?? end)
    }

    @Test("跨年周按真实完成时刻取数，跨周和未排期互斥，计划完成率与日历一致")
    func completionAndPlan() throws {
        let before = start.addingTimeInterval(-S.step), last = end.addingTimeInterval(-S.step)
        let late = S.item("late", .done, planned: before, completed: last)
        let early = S.item("early", .done, planned: end, completed: start)
        let planned = S.item("planned", .done, planned: start, completed: start)
        var extra = S.item("extra", .done, completed: last)
        extra.extra = true
        let unknown = S.item("unknown", .done, planned: start)
        let previous = S.item("previous", .done, planned: start, completed: before)
        let next = S.item("next", .done, planned: last, completed: end)
        let pending = S.item("pending", .doing, planned: last)
        let cancelled = S.item("cancelled", .cancelled, planned: start)
        let missing = S.item("missing", .done, planned: start, completed: last, missing: true)
        let items = [planned, previous, late, early, extra, unknown, next, pending, cancelled, missing]
        let week = try report(items)
        #expect(week.start == start && week.end == end && week.opened == end)
        #expect(WeekPolicy.key(end) == "2027-01-04")
        #expect(week.completed == [late, extra, planned, early])
        #expect(week.carried == 2 && week.unscheduled == 1)
        #expect(week.stats == PlanStats([planned, previous, unknown, next, pending]))
        #expect(week.stats.unknownTime == 1 && week.stats.total == 5)
        let atStart = try report(items, now: start)
        #expect(atStart.completed == [planned, early])
        #expect(atStart.stats == week.stats)
        let days = PlanFilter(scope: .week, focus: start).dates
        let daily = try days.reversed().flatMap {
            try WorkDay.make(items: items, catalog: S.catalog(items), filter: .init(), date: $0, now: end).completed
        }
        #expect(week.completed == daily)
    }

    @Test("逾期以周末或打开时刻较早者为界，实时下周只看独立计划，两个可选列表各自完整")
    func pendingSections() throws {
        let now = start.addingTimeInterval(S.step)
        let last = end.addingTimeInterval(-S.step), lastNext = following.addingTimeInterval(-S.step)
        let overlap = S.item("both", .doing, planned: lastNext, due: start)
        let exact = S.item("exact", due: now)
        let parent = S.item(S.parent, planned: end, due: end)
        let child = S.item("child", due: last)
        let items = [child, exact, parent, overlap, S.item("later", planned: following),
                     S.item("done", .done, planned: end, completed: end, due: start),
                     S.item("cancelled", .cancelled, planned: end, due: start),
                     S.item("missing", planned: end, due: start, missing: true)]
        let catalog = S.catalog(items, parents: ["child": S.parent])
        let current = try report(items, catalog: catalog, now: now)
        #expect(current.overdue == [overlap] && current.upcoming == [parent, overlap])
        let past = try report(items, catalog: catalog, now: following)
        #expect(past.overdue == [overlap, exact, child])
        #expect(past.upcoming == [parent, overlap])
        #expect(past.stats.total == .zero && past.completed.isEmpty)
    }

    @Test("客户按当前目录分支归并，多来源只接受匹配的项目标识，同时保留标签和父级搜索")
    func filtersAndCurrentDirectory() throws {
        var parent = S.item(S.parent, project: S.c)
        parent.title = S.query
        let child = S.item("child", .done, completed: start, project: S.c, tags: [S.tag])
        let stale = PlanFacet(id: S.east.id, path: ["旧客户", "旧项目"])
        let local = PlanItem(title: "本地工作", status: .done, planned: start, completed: start, project: stale)
        let markdown = PlanItem(title: "文档工作", origin: .markdown, status: .done, completed: start,
                                key: EntryKey(library: UUID(), document: UUID()), project: S.a, tags: [S.tag],
                                markdown: .init(line: 1, text: "保密原文", heading: nil))
        let foreign = PlanItem(title: "外部", status: .done, completed: start,
                               project: .init(id: "unknown", path: S.a.path))
        let pending = S.item("pending", planned: end, project: S.c)
        let items = [parent, child, local, markdown, foreign, pending,
                     S.item("outside", .done, completed: start, project: S.b),
                     S.item("cancelled", .cancelled, planned: start, project: S.a)]
        let catalog = S.catalog(items, parents: ["child": S.parent])
        let basic = try report(items, catalog: catalog, filter: .init(folderID: S.branch.id))
        #expect(basic.completed == [child])
        let mixed = try report(items, catalog: catalog, filter: S.customer)
        #expect(mixed.completed.map(\.id) == [child.id, local.id, markdown.id])
        #expect(mixed.completed.first { $0.id == local.id }?.project == S.c && local.project == stale)
        #expect(mixed.stats.total == 1 && mixed.stats.finished == 1)
        #expect(mixed.groups.count == 1 && mixed.groups.first?.id == S.branch.id)
        #expect(mixed.groups.first?.count == 3 && mixed.groups.first?.projects.count == 2)
        #expect(mixed.customer(for: pending)?.name == S.branch.name)
        #expect(mixed.scope.contains(CustomerSources.all.label) && !mixed.scope.contains(S.branch.id))
        var filter = S.customer
        filter.project = .project(S.east.id)
        filter.tag = .tag(S.tag.id)
        filter.query = S.query
        let narrowed = try report(items, catalog: catalog, filter: filter)
        #expect(narrowed.completed == [child] && narrowed.upcoming.isEmpty)
        #expect(!narrowed.scope.contains(S.query) && !narrowed.scope.contains(S.east.id))
        #expect(narrowed.scope.contains(S.tag.name) && narrowed.scope.contains(S.east.name))
        filter = S.customer
        filter.query = "旧客户"
        #expect(try report(items, catalog: catalog, filter: filter).completed.isEmpty)
        filter.query = S.east.name
        #expect(try report(items, catalog: catalog, filter: filter).completed.map(\.id) == [child.id, local.id])
    }

    @Test("重名客户和项目按标识区分，收件箱与根目录独立保留，隐藏待办不参与编号")
    func groupedByImmediateFolder() throws {
        let items = [S.item("one", .done, completed: start, project: S.a),
                     S.item("two", .done, completed: start, project: S.b),
                     S.item("three", .done, completed: start, project: S.c),
                     S.item("four", .done, completed: start, project: S.d),
                     S.item("five", .done, completed: start, project: S.e),
                     S.item("six", .done, completed: start), S.item("seven", .done, completed: start, project: S.a)]
        let week = try report(items)
        #expect(week.groups.map(\.id) == [S.branch.id, S.twin.id, S.nested.id, nil, S.other.id])
        #expect(week.groups.map(\.count) == [2, 1, 1, 2, 1])
        let projects = week.groups.flatMap(\.projects)
        #expect(Set(week.groups.map(\.id)).count == week.groups.count)
        #expect(Set(projects.map(\.id)).count == projects.count)
        #expect(projects.first?.items.map(\.title) == ["one", "seven"])
        let draft = WorkWeekDraft(start: start)
        let output = try WorkWeekReport(week: week).make(draft)
        for label in ["客户 1 · 书屋", "客户 2 · 书屋", "客户 4 · 其他工作",
                      "项目 1 · 书展", "项目 2 · 书展", "项目 4 · 收件箱", "项目 5 · 书展（1）"] {
            #expect(output.body.contains(label))
        }
        #expect(!output.body.contains(PlanPolicy.separator) && !output.body.contains("project") && !output.body.contains("folder"))
        let hidden = S.item("future", planned: end, project: S.b)
        let one = try report([items[0], hidden])
        #expect(one.groups.first?.owner?.name == S.branch.name && one.groups.first?.projects.first?.facet?.name == S.north.name)
        #expect(one.customer(for: hidden)?.id == S.twin.id)
    }

    @Test("重复任务各历史实例分别计入，下一次任务只出现在下周待办")
    func recurring() throws {
        let next = S.item("cycle", planned: end)
        var first = S.item("cycle.1", .done, completed: start)
        var second = S.item("cycle.2", .done, completed: start)
        first.title = next.title
        first.reviewID = next.id
        second.title = next.title
        let rows = [next, first, second]
        var catalog = S.catalog(rows)
        let past = OmniCatalog.CompletionState(repeating: false, past: true, modified: nil)
        catalog.completionStates = ["cycle": .init(repeating: true, past: false, modified: nil),
                                    "cycle.1": past, "cycle.2": past]
        let result = try report(rows, catalog: catalog)
        #expect(result.completed == [first, second] && result.upcoming == [next])
        #expect(result.groups.first?.count == 2)
    }

    @Test("空范围保留有效标题，失效条件、无效日期和重复记录不放宽筛选")
    func validation() throws {
        let vacant = try report([], filter: .init(folderID: S.vacant.id, sources: .all))
        #expect(!vacant.scope.isEmpty && vacant.completed.isEmpty && vacant.groups.isEmpty)
        #expect(vacant.stats == PlanStats())
        for filter in [OmniTodayIndex.Filter(sources: .all), .init(folderID: "missing"),
                       .init(project: .inbox, folderID: S.branch.id),
                       .init(project: .project(S.south.id), folderID: S.branch.id),
                       .init(tag: .tag("missing")), .init(query: "非法\n输入"),
                       .init(query: String(repeating: "字", count: PlannerLayout.filterLimit + 1))] {
            #expect(throws: Problem.self) { try report([], filter: filter) }
        }
        for date in [S.invalidDate, .distantPast, .distantFuture, start.addingTimeInterval(S.step), end] {
            #expect(throws: Problem.self) { try report([], week: date, now: start) }
        }
        #expect(throws: Problem.self) { try report([], now: S.invalidDate) }
        let row = S.item("one", .done, completed: start)
        #expect(throws: Problem.self) { try report([row, row]) }
        #expect(throws: Problem.self) { try report([S.item("bad", .done, completed: S.invalidDate)]) }
    }

    @Test("一万项同刻完成按目录顺序保留，各客户和项目只统计一次")
    func fullDirectory() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { offset in
            S.item("task\(offset)", .done, completed: start, project: offset.isMultiple(of: 2) ? S.a : S.b)
        }
        let week = try report(rows)
        #expect(week.completed.map(\.id) == rows.map(\.id))
        #expect(week.groups.count == 2 && week.groups.allSatisfy { $0.projects.count == 1 })
        #expect(week.groups.reduce(Int.zero) { $0 + $1.count } == rows.count)
        #expect(week.unscheduled == rows.count && week.carried == .zero)
    }

    @Test("已取消的生成不返回部分周报")
    func cancellation() async throws {
        let monday = start
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try WorkWeek.make(items: [], catalog: S.catalog([]), filter: .init(), start: monday, now: monday)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
