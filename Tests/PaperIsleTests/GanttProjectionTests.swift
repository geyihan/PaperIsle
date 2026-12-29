import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图排期、层级与客户范围")
struct GanttProjectionTests {
    private enum Sample {
        static let ancestorID = "ancestor", middleID = "middle", leafID = "leaf"
        static let earlierID = "earlier", laterID = "later"
        static let folder = OmniCatalog.Folder(id: "first", name: "书展", parentID: nil)
        static let other = OmniCatalog.Folder(id: "other", name: folder.name, parentID: nil)
        static let empty = OmniCatalog.Folder(id: "empty", name: "备选", parentID: nil)
        static let project = OmniCatalog.Project(id: "main", name: "筹备", folderID: folder.id)
        static let sibling = OmniCatalog.Project(id: "second", name: project.name, folderID: other.id)
        static let main = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let foreign = PlanFacet(id: sibling.id, path: main.path)
        static let tag = PlanFacet(id: "print", path: ["印刷"])
        static let nested = PlanFacet(id: "check", path: tag.path + ["校对"])

        static func remote(_ id: String, day: Date? = nil, project: PlanFacet? = main,
                           tags: [PlanFacet] = []) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, planned: day, project: project, tags: tags, remoteID: id)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
            OmniCatalog(folders: [folder, other, empty], projects: [project, sibling],
                        taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: parents,
                        tags: [tag, nested], plannedDates: [:], displayOnly: [])
        }
    }

    private typealias S = Sample
    private let before: Date, start: Date, now: Date, end: Date, after: Date

    init() throws {
        start = try WeekPolicy.decode("2026-12-14")
        before = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: start))
        now = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: start))
        end = try WeekPolicy.decode("2026-12-21")
        after = try WeekPolicy.decode("2026-12-28")
    }

    private func projects(_ items: [PlanItem], catalog: OmniCatalog? = nil,
                          preferences: PlanPreferences = .init(), filter: PlanFilter? = nil) throws -> [GanttProjection.Project] {
        try GanttProjection.make(items: items, catalog: catalog, preferences: preferences,
                                 filter: filter ?? .init(focus: start), interval: .init(start: start, end: end),
                                 now: now).projects
    }

    @Test("标签筛选隐藏中间节点时后代作为独立根且不保留时段外祖先")
    func tagFilterPromotesDescendantsAcrossHiddenParent() throws {
        var preferences = PlanPreferences()
        preferences.group = .tag
        let filter = PlanFilter(focus: start, selected: [S.tag.id])

        let inWindow = [
            S.remote(S.ancestorID, day: start, tags: [S.tag]),
            S.remote(S.middleID, day: start),
            S.remote(S.leafID, day: start, tags: [S.tag]),
        ]
        let chainParents = [S.middleID: S.ancestorID, S.leafID: S.middleID]
        let endpointProject = try #require(try projects(
            inWindow, catalog: S.catalog(inWindow, parents: chainParents),
            preferences: preferences, filter: filter
        ).first)
        #expect(endpointProject.rows.map(\.item.title) == [S.ancestorID, S.leafID])
        #expect(endpointProject.rows.map(\.depth) == [0, 0])
        #expect(endpointProject.rows.map(\.hasChildren) == [false, false])
        #expect(endpointProject.total == 1)

        let outOfWindow = [
            S.remote(S.ancestorID, day: before, tags: [S.tag]),
            S.remote(S.middleID, day: start),
            S.remote(S.leafID, day: start, tags: [S.tag]),
        ]
        let prunedProject = try #require(try projects(
            outOfWindow, catalog: S.catalog(outOfWindow, parents: chainParents),
            preferences: preferences, filter: filter
        ).first)
        #expect(prunedProject.rows.map(\.item.title) == [S.leafID])
        #expect(prunedProject.rows.map(\.depth) == [0])
        #expect(prunedProject.rows.map(\.hasChildren) == [false])
        #expect(prunedProject.total == 1)

        let withSiblings = [
            S.remote(S.ancestorID, day: before, tags: [S.tag]),
            S.remote(S.earlierID, day: start, tags: [S.tag]),
            S.remote(S.middleID, day: start),
            S.remote(S.laterID, day: start, tags: [S.tag]),
            S.remote(S.leafID, day: start, tags: [S.tag]),
        ]
        let siblingParents = [S.earlierID: S.ancestorID, S.middleID: S.ancestorID,
                              S.laterID: S.ancestorID, S.leafID: S.middleID]
        let period = try GanttPeriod(focus: start, zoom: .day, now: now)
        let projection = try GanttProjection.make(
            items: withSiblings, catalog: S.catalog(withSiblings, parents: siblingParents),
            preferences: preferences, filter: filter, interval: .init(start: start, end: end), now: now
        )
        let siblingProject = try #require(projection.projects.first)
        #expect(siblingProject.rows.map(\.item.title) == [S.ancestorID, S.earlierID, S.laterID, S.leafID])
        #expect(siblingProject.rows.map(\.depth) == [0, 1, 1, 0])
        #expect(siblingProject.rows.map(\.hasChildren) == [true, false, false, false])
        #expect(siblingProject.total == 3)
        let root = try #require(withSiblings.first)
        let listing = try GanttListing(period: period, projection: projection, selection: .init(collapsed: [root.id]))
        let titles = listing.lines.compactMap { line -> String? in
            guard case .task(let row, _) = line else { return nil }
            return row.item.title
        }
        #expect(titles == [S.ancestorID, S.leafID])
    }

    @Test("半开周界按跨度相交，单点、未排期和逾期按各自日期判断")
    func windowEdges() throws {
        let span = PlanItem(title: "跨周", planned: before, due: after)
        let due = PlanItem(title: "周一截止", due: start)
        let onTime = PlanItem(title: "刚截止", planned: start, due: now)
        let undated = PlanItem(title: "未排期")
        let tasks = [span, due, onTime, undated, PlanItem(title: "上周", planned: before, due: before),
                     PlanItem(title: "下周开始", planned: end), PlanItem(title: "下周截止", due: end),
                     PlanItem(title: "下周完成", status: .done, completed: end)]
        let project = try #require(projects(tasks).first)
        #expect(project.rows.map(\.id) == [span.id, due.id, onTime.id, undated.id])
        #expect(project.rows.filter(\.overdue).map(\.id) == [due.id])
        #expect(project.summaryStart == before && project.summaryEnd == after)
        #expect(project.total == tasks.count && project.finished == 1)
        let single = try #require(projects([due]).first)
        #expect(single.summaryStart == start && single.summaryEnd == start)
    }

    @Test("倒置日期仅匹配端点，完成点和冲突均不扩展项目条")
    func markers() throws {
        let conflict = PlanItem(title: "截止在先", planned: after, due: start)
        let outside = PlanItem(title: "冲突跨过整周", planned: after, due: before)
        let early = PlanItem(title: "提前完成", status: .done, planned: end, completed: now)
        let done = PlanItem(title: "逾期完成", status: .done, completed: start, due: before)
        let project = try #require(projects([conflict, outside, early, done]).first)
        #expect(project.rows.map(\.id) == [conflict.id, early.id, done.id])
        #expect(project.rows.filter(\.conflict).map(\.id) == [conflict.id])
        #expect(project.rows.filter(\.overdue).map(\.id) == [conflict.id])
        #expect(project.summaryStart == nil && project.summaryEnd == nil)
    }

    @Test("命中后代保留上下文，跟随排期不落盘，末级任务进度含其他时段")
    func hierarchy() throws {
        let root = S.remote("root", day: before)
        let child = S.remote("child", day: start)
        let grandchild = S.remote("leaf")
        var future = S.remote("future", day: end)
        future.status = .done
        future.completed = after
        var extra = S.remote("extra", day: now)
        extra.extra = true
        var missing = S.remote("missing", day: start)
        missing.missing = true
        var cancelled = S.remote("cancelled", day: now)
        cancelled.status = .cancelled
        let items = [root, child, grandchild, future, extra, missing, cancelled]
        let catalog = S.catalog(items, parents: ["child": "root", "leaf": "child", "future": "root",
                                                 "extra": "root", "cancelled": "root"])
        let project = try #require(projects(items.reversed(), catalog: catalog).first)
        #expect(project.rows.map(\.id) == [root.id, child.id, grandchild.id, extra.id])
        #expect(project.rows.map(\.depth) == [0, 1, 2, 1])
        #expect(project.rows.map(\.hasChildren) == [true, true, false, false])
        let follower = try #require(project.rows.first { $0.inherited })
        #expect(follower.id == grandchild.id && follower.planned == start && follower.item.planned == nil)
        #expect(project.total == 2 && project.finished == 1)
        #expect(project.summaryStart == start && project.summaryEnd == now)
    }

    @Test("取消的中间节点阻断跟随，完成点不借用仍在变动的父级排期")
    func exceptions() throws {
        let root = S.remote("root", day: after)
        var cancelled = S.remote("cancelled", day: start)
        cancelled.status = .cancelled
        let leaf = S.remote("leaf")
        var done = S.remote("done")
        done.status = .done
        done.completed = now
        let items = [root, cancelled, leaf, done]
        let catalog = S.catalog(items, parents: ["cancelled": "root", "leaf": "cancelled", "done": "root"])
        let project = try #require(projects(items, catalog: catalog, filter: .init(focus: start, showCancelled: true)).first)
        #expect(project.rows.map(\.id) == [root.id, leaf.id, done.id])
        #expect(project.rows.map(\.depth) == [0, 1, 1])
        #expect(project.rows.dropFirst().allSatisfy { !$0.inherited && $0.planned == nil })
        #expect(project.total == 2 && project.finished == 1)
        #expect(project.summaryStart == nil && project.summaryEnd == nil)
    }

    @Test("本地新建任务选用已有项目，甘特图合并项目、进度和配色，仍按来源筛选")
    func sharedProject() throws {
        let parent = S.remote("parent", day: start)
        let child = S.remote("child")
        var form = PlanForm(PlanItem(title: "整理资料", status: .done, planned: now, completed: now),
                            choices: [parent, child])
        form.project = S.main.fullName
        let local = try form.checked(now: now)
        #expect(local.origin == .local && local.project == S.main && local.remoteID == nil)
        let items = [parent, child, local]
        let catalog = S.catalog(items, parents: ["child": "parent"])
        let period = try GanttPeriod(focus: start, zoom: .day, now: now)
        let remoteOnly = try #require(projects(items, catalog: catalog, filter: .init(focus: start, source: .omniFocus)).first)
        #expect(remoteOnly.rows.map(\.id) == [parent.id, child.id])
        #expect(remoteOnly.total == 1 && remoteOnly.finished == 0)
        let localOnly = try #require(projects(items, catalog: catalog, filter: .init(focus: start, source: .local)).first)
        #expect(localOnly.rows.map(\.id) == [local.id])
        #expect(localOnly.total == 1 && localOnly.finished == 1)
        #expect(localOnly.id == remoteOnly.id)

        let projection = try GanttProjection.make(items: items, catalog: catalog, preferences: .init(group: .project),
                                                  filter: .init(focus: start, selected: [S.main.id]),
                                                  interval: period.interval, now: now)
        #expect(projection.projects.count == 1)
        let group = try #require(projection.projects.first)
        #expect(group.title == S.main.fullName && group.id == remoteOnly.id)
        #expect(group.finished == 1 && group.total == 2)
        #expect(group.summaryStart == start && group.summaryEnd == now)
        #expect(group.rows.count == items.count && Set(group.rows.map(\.id)) == Set(items.map(\.id)))
        #expect(group.rows.first { $0.id == child.id }?.inherited == true)
        let listing = try GanttListing(period: period, projection: projection, selection: .init(projects: [remoteOnly.id]))
        #expect(listing.buckets.count == 1 && listing.buckets.first?.count == items.count)
        #expect(listing.lines.count == items.count + 1)
        for line in listing.lines {
            #expect(GanttPalette.block(for: line, colorByProject: true) == GanttPalette.projectColor(group.id))
        }
    }

    @Test("项目移动后，旧路径的本地与 Markdown 任务按原标识归组，路径只在展示时更新")
    func sharedProjectAfterMove() throws {
        let old = PlanFacet(id: S.main.id, path: ["旧目录", S.main.name])
        let local = PlanItem(title: "准备", planned: start, project: old)
        let markdown = PlanItem(title: "校稿", origin: .markdown, planned: start,
                                key: EntryKey(library: UUID(), document: UUID()), project: old,
                                markdown: .init(line: 1, text: "- [ ] 校稿", heading: nil))
        let remote = S.remote("remote", day: now)
        let items = [local, remote, markdown]
        let catalog = S.catalog(items)
        for cache in [catalog, nil] {
            for order in [items, Array(items.reversed())] {
                let result = try projects(order, catalog: cache)
                #expect(result.map(\.title) == [S.main.fullName])
                let group = try #require(result.first)
                #expect(group.total == items.count)
                #expect(group.rows.first { $0.id == local.id }?.item == local)
                #expect(group.rows.first { $0.id == markdown.id }?.item == markdown)
            }
        }
        let empty = try projects([local], catalog: S.catalog([local]))
        #expect(empty.map(\.title) == [S.main.fullName])
        let conflict = S.remote("different", day: now, project: old)
        #expect(throws: Problem.self) { try projects(items + [conflict]) }
    }

    @Test("同名项目按标识隔离，客户、来源及标签取交集，隐藏父项仍供给日期")
    func scope() throws {
        let root = S.remote("root", day: start)
        let child = S.remote("child", tags: [S.nested, S.tag])
        let other = S.remote("other", day: start, project: S.foreign, tags: [S.nested])
        let local = PlanItem(title: "本地", planned: now, project: S.main, tags: [S.nested])
        let tasks = [root, child, other, local]
        let catalog = S.catalog(tasks, parents: ["child": "root"])
        let all = try projects(tasks, catalog: catalog)
        #expect(Set(all.map(\.id)).count == 2 && Set(all.map(\.title)).count == 2)
        #expect(all.allSatisfy { $0.title.hasPrefix(S.main.fullName) })
        #expect(all.first { $0.rows.contains { $0.id == local.id } }?.rows.count == 3)
        var outside = other
        outside.planned = after
        let visible = try projects([root, child, outside, local], catalog: catalog)
        #expect(visible.count == 1 && visible.allSatisfy { row in
            all.contains { $0.id == row.id && $0.title == row.title }
        })
        let branch = try #require(PlanTagTree(tasks).parent[S.nested.id])
        var filter = PlanFilter(focus: start, source: .omniFocus, selected: [branch],
                                customer: .init(folderID: S.folder.id, tagID: S.nested.id))
        let preferences = PlanPreferences(collapsed: [branch])
        let scoped = try projects(tasks, catalog: catalog, preferences: preferences, filter: filter)
        let project = try #require(scoped.first)
        #expect(scoped.count == 1 && project.total == 1 && project.title == S.main.fullName)
        #expect(project.rows.map(\.id) == [child.id] && project.rows.first?.depth == 0)
        #expect(project.rows.first?.inherited == true && project.rows.first?.planned == start)
        filter.selected = [S.foreign.id]
        #expect(try projects(tasks, catalog: catalog, preferences: .init(group: .project), filter: filter).isEmpty)
        filter.selected = [S.nested.id, S.tag.id]
        #expect(try projects(tasks, catalog: catalog, filter: filter).flatMap(\.rows).map(\.id) == [child.id])
        filter.customer = .init(folderID: S.empty.id)
        #expect(try projects(tasks, catalog: catalog, filter: filter).isEmpty)
        filter.customer = .init(folderID: "removed")
        #expect(throws: Problem.self) { try projects(tasks, catalog: catalog, filter: filter) }
        filter.customer = .init(folderID: S.folder.id)
        #expect(throws: Problem.self) { try projects(tasks, filter: filter) }
        filter.source = .local
        #expect(throws: Problem.self) { try projects(tasks, catalog: catalog, filter: filter) }
    }

    @Test("旧缓存、收件箱、本地与 Markdown 支持来源和知识库筛选")
    func legacy() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let markdown = PlanItem(title: "校稿", origin: .markdown, key: key,
                                markdown: .init(line: 1, text: "- [ ] 校稿", heading: nil))
        let local = PlanItem(title: "本地")
        let inbox = S.remote("inbox", project: nil)
        let items = [markdown, local, inbox, S.remote("legacy", day: now)]
        let all = try projects(items)
        #expect(all.count == 3 && all.flatMap(\.rows).count == items.count)
        let preferences = PlanPreferences(group: .library)
        var filter = PlanFilter(focus: start, selected: [key.library.uuidString])
        #expect(try projects(items, preferences: preferences, filter: filter).flatMap(\.rows).map(\.id) == [markdown.id])
        filter.source = .omniFocus
        #expect(try projects(items, preferences: preferences, filter: filter).isEmpty)
        filter.selected = [PlanProjection.unassigned]
        #expect(try projects(items, preferences: .init(group: .project), filter: filter).flatMap(\.rows).map(\.id) == [inbox.id])
    }

    @Test("非法标识、环路、时间窗口和超限快照拒绝投影")
    func invalid() throws {
        let task = S.remote("root")
        let renamed = PlanFacet(id: S.main.id, path: ["旧项目名"])
        #expect(throws: Problem.self) { try projects([task, task]) }
        #expect(throws: Problem.self) { try projects([task, S.remote("root")]) }
        #expect(throws: Problem.self) { try projects([task, S.remote("other", project: renamed)]) }
        #expect(throws: Problem.self) { try projects([task], catalog: S.catalog([task], parents: ["root": "root"])) }
        #expect(throws: Problem.self) { try projects([task], filter: .init(focus: start, selected: [""])) }
        #expect(throws: Problem.self) { try projects(Array(repeating: task, count: PlanPolicy.maxItems + 1)) }
        #expect(throws: Problem.self) {
            try GanttProjection.make(items: [task], catalog: nil, preferences: .init(), filter: .init(focus: start),
                                     interval: .init(start: start, end: start), now: now)
        }
    }

    @Test("请求取消后不返回部分行")
    func cancellation() async {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try self.projects([S.remote("root")])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("完整层级决定改期权限，隐藏的下级和重复祖先不能绕过限制")
    func protectedRows() throws {
        let parent = S.remote("parent", day: start)
        let hidden = S.remote("hidden", day: after)
        let series = S.remote("series", day: before)
        let child = S.remote("child", day: start)
        let open = S.remote("open", day: start)
        let items = [parent, hidden, series, child, open]
        var catalog = S.catalog(items, parents: [hidden.title: parent.title, child.title: series.title])
        catalog.completionStates = Dictionary(uniqueKeysWithValues: items.map {
            ($0.title, .init(repeating: $0.id == series.id, past: false, modified: nil))
        })
        let filter = PlanFilter(focus: start, customer: .init(folderID: S.folder.id))
        let rows = try #require(projects(items, catalog: catalog, filter: filter).first?.rows)
        #expect(rows.first(where: { $0.id == parent.id })?.hasChildren == false)
        #expect(rows.contains { $0.id == child.id })
        #expect(rows.filter(\.canMove).map(\.id) == [open.id])
    }

    @Test("满额混合来源只构建一次权限索引，所有独立排期都能定位")
    func capacity() throws {
        let ids = (0..<PlanPolicy.maxRemote).map { "task\($0)" }
        let remote = ids.map { S.remote($0, day: start) }
        var catalog = S.catalog(remote)
        let state = OmniCatalog.CompletionState(repeating: false, past: false, modified: nil)
        catalog.completionStates = Dictionary(uniqueKeysWithValues: ids.map { ($0, state) })
        let local = (remote.count..<PlanPolicy.maxItems).map {
            PlanItem(title: "本机排期\($0)", planned: start, project: S.main)
        }
        let period = try GanttPeriod(focus: start, zoom: .week, now: start)
        let projection = try GanttProjection.make(items: remote + local, catalog: catalog, preferences: .init(),
                                                  filter: .init(focus: start), interval: period.interval, now: start)
        let project = try #require(projection.projects.first)
        #expect(project.total == PlanPolicy.maxItems)
        #expect(project.rows.count == PlanPolicy.maxItems)
        #expect(project.rows.allSatisfy { $0.canMove })
        let listing = try GanttListing(period: period, projection: projection, selection: .init())
        let index = try #require(listing.lines.indices.last)
        let task = try #require(project.rows.last?.item)
        let plot = CGRect(x: .zero, y: CGFloat(index) * GanttUI.row,
                          width: PlannerLayout.base.width, height: GanttUI.row)
        let press = CGPoint(x: try #require(period.position(of: start)) * plot.width, y: plot.midY)
        var gesture = GanttDragSession(listingID: listing.id, index: index, task: task, plot: plot, press: press)
        for (offset, band) in period.dayBands.enumerated() where offset > .zero {
            let point = CGPoint(x: (band.start + band.end) * GanttUI.mid * plot.width, y: plot.midY)
            #expect(gesture.matches(listing))
            let candidate = gesture.update(to: point, period: period)
            let target = try #require(candidate)
            #expect(target.distance == offset && !target.conflict)
        }
    }

    @MainActor
    @Test("客户甘特图本机改期更新日历、今日任务和日报，外部计划与已存周复盘保持不变")
    func customerReschedule() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let id = S.project.id + S.tag.id
        let record = OmniPlanRecord(id: id, title: S.tag.name, project: S.main, tags: [S.tag],
                                    planned: start, due: end, completed: nil, status: .open)
        var catalog = S.catalog([S.remote(id, day: start)])
        catalog.plannedDates = [id: start]
        catalog.completionStates = [id: .init(repeating: false, past: false, modified: nil)]
        try store.mergeSnapshot(.init(items: [record], catalog: catalog), links: [], at: start)
        try store.saveWeek(start: start, notes: .init(), version: store.generation)
        let snapshot = store.weeks
        let task = try #require(store.items.first)
        let move = try GanttMove(item: task, target: now, version: store.generation, store: store)
        try move.saveLocal(day: now, reason: S.tag.name, store: store)
        let reloaded = PlanStore(home: home)
        let item = try #require(reloaded.items.first)
        #expect(reloaded.weeks == snapshot && !snapshot.isEmpty)
        #expect(item.original == start && item.planned == now && item.remotePlan == start && item.due == end)
        #expect(reloaded.catalog == catalog)
        let scope = OmniCustomerScope(folderID: S.folder.id, projectID: S.project.id, tagID: S.tag.id)
        var filter = PlanFilter(focus: start)
        filter.setCustomer(scope)
        let calendar = try PlanProjection.make(items: reloaded.items, preferences: .init(), filter: filter, catalog: catalog)
        #expect(calendar.days.filter { !$0.items.isEmpty }.map(\.date) == [now])
        let chart = try #require(projects(reloaded.items, catalog: catalog, filter: filter).first)
        #expect(chart.summaryStart == now && chart.summaryEnd == end && chart.total == 1)
        let today = try OmniTodayIndex(catalog: catalog, items: reloaded.items)
        #expect(try today.page(now: start).group(containing: item.id) == nil)
        #expect(try today.page(now: now).group(containing: item.id) == .planned)
        let report = try WorkDay.make(items: reloaded.items, catalog: catalog, filter: .init(customer: scope),
                                      date: start, now: start)
        #expect(report.upcoming.map(\.id) == [item.id] && report.pending.isEmpty)
    }

    @Test("万级子任务复用一份层级与排期索引")
    func largeTree() throws {
        let root = S.remote("root", day: start)
        let ids = (1..<PlanPolicy.maxRemote).map { "leaf\($0)" }
        let tasks = [root] + ids.map { S.remote($0) }
        let parents = Dictionary(uniqueKeysWithValues: ids.map { ($0, root.title) })
        let project = try #require(projects(tasks, catalog: S.catalog(tasks, parents: parents)).first)
        #expect(project.rows.count == PlanPolicy.maxRemote && project.total == ids.count)
        #expect(project.rows.last?.inherited == true && project.rows.last?.planned == start)
    }
}
