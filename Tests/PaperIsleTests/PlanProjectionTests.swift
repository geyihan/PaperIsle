import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct PlanProjectionTests {
    private let calendar = PlanPolicy.calendar
    private let dev = PlanFacet(id: "dev", path: ["工作", "研发"])
    private let ops = PlanFacet(id: "ops", path: ["工作", "运维"])
    private let urgent = PlanFacet(id: "urgent", path: ["紧急"])
    private let key = EntryKey(library: UUID(), document: UUID())

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) throws -> Date {
        let components = DateComponents(year: year, month: month, day: day, hour: hour)
        return try #require(calendar.date(from: components))
    }

    @Test func weeklyExampleKeepsUnplannedWorkOutOfBothSidesOfTheRate() throws {
        let monday = try date(2026, 12, 7)
        let next = try date(2026, 12, 8)
        let onTime = try date(2026, 12, 7, hour: 23)
        var rows = (0..<16).map { index in
            PlanItem(title: "已完成 \(index)", status: .done, planned: monday, original: monday,
                     completed: index < 4 ? onTime : next)
        }
        rows += (0..<3).map { PlanItem(title: "执行中 \($0)", status: .doing, planned: next) }
        rows.append(PlanItem(title: "未开始", planned: next))
        rows.append(PlanItem(title: "临时排查", status: .done, planned: next, completed: next, extra: true))
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: .init(focus: next))
        let stats = page.stats
        #expect(page.rows.count == 21 && page.count == 21)
        #expect(stats.total == 20 && stats.finished == 16 && stats.rate == "80%")
        #expect(stats.extras == 1 && stats.unplanned == 1)
        #expect(stats.onTime == 4 && stats.late == 12 && stats.postponed == 0)
        #expect(stats.running == 3 && stats.waiting == 1 && stats.cancelled == 0)
        let tuesday = try #require(page.days.first { $0.date == next })
        #expect(tuesday.stats.total == 4 && tuesday.stats.finished == 0 && tuesday.stats.extras == 1)
        #expect(PlanStats(rows.filter(\.extra)).rate == "—")
    }

    @Test func droppedWeekDoesNotMakeNineNewPlansOrDepressTheRate() throws {
        let monday = try date(2026, 12, 14)
        let days = PlanFilter(focus: monday).dates
        let offsets = [0, 1, 2, 3, 4, 4, 5, 6, 6]
        let tasks = offsets.enumerated().map { offset, index in
            PlanItem(title: "已放弃的任务 \(offset)", origin: .omniFocus, status: .cancelled,
                     planned: days[index], tags: [dev], remoteID: "closed_\(offset)")
        }
        for scope in [PlanScope.day, .week, .month] {
            let filter = PlanFilter(scope: scope, focus: monday)
            let page = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter)
            #expect(page.count == 0 && page.buckets.isEmpty && page.rows.isEmpty)
            #expect(page.days.allSatisfy { $0.items.isEmpty && $0.stats.rate == "—" })
            #expect(page.stats.rate == "—" && !page.stats.hasReportRows)
            #expect(page.hiddenCancelled == (scope == .day ? 1 : tasks.count))
        }
        let review = try PlanProjection.make(items: tasks, preferences: .init(), filter: .init(scope: .review, focus: monday))
        #expect(review.count == tasks.count && review.stats.cancelled == tasks.count)
        #expect(review.stats.total == 0 && review.stats.waiting == 0 && review.stats.rate == "—")
        #expect(review.hiddenCancelled == 0 && review.stats.hasReportRows)
    }

    @Test func cancelledWorkDoesNotContributeToWorkloadEvenWhenVisible() throws {
        let monday = try date(2026, 12, 14), tuesday = try date(2026, 12, 15)
        let change = PlanMove(from: monday, to: tuesday, reason: "改期", at: monday)
        let tasks = [
            PlanItem(title: "已完成", status: .done, planned: tuesday, completed: tuesday),
            PlanItem(title: "下一项", planned: tuesday),
            PlanItem(title: "开发中", status: .doing, planned: tuesday),
            PlanItem(title: "临时工作", status: .done, planned: tuesday, completed: tuesday, extra: true),
            PlanItem(title: "原计划", status: .cancelled, planned: tuesday, original: monday, moves: [change]),
            PlanItem(title: "临时取消", status: .cancelled, planned: tuesday, original: monday, extra: true, moves: [change])
        ]
        for show in [false, true] {
            let filter = PlanFilter(scope: .day, focus: tuesday, showCancelled: show)
            let page = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter)
            let stats = page.stats
            #expect(stats.total == 3 && stats.finished == 1 && stats.rate == "33%")
            #expect(stats.waiting == 1 && stats.running == 1 && stats.postponed == 0)
            #expect(stats.unplanned == 1 && stats.extras == 1 && stats.cancelled == (show ? 2 : 0))
            #expect(page.days.first?.stats == stats)
        }
    }

    @Test func unscheduledCancellationsCanBeRecoveredAndFiltersStayScoped() throws {
        let day = try date(2026, 12, 14)
        let closed = PlanItem(title: "暂不安排", status: .cancelled, tags: [dev, ops])
        let remote = PlanItem(title: "外部放弃", origin: .omniFocus, status: .cancelled, remoteID: "dropped")
        let tasks = [closed, remote, PlanItem(title: "已排期", status: .cancelled, planned: day)]
        var filter = PlanFilter(scope: .unscheduled, focus: day, source: .local, selected: [dev.id, ops.id])
        let empty = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter)
        #expect(empty.rows.isEmpty && empty.selected == filter.selected && empty.hiddenCancelled == 1)
        #expect(empty.buckets.allSatisfy { $0.count == .zero })
        let groups = try PlanProjection.make(items: tasks, preferences: .init(hideEmpty: false), filter: filter)
        // Showing empty groups also retains the untagged scheduled task's bucket.
        #expect(Set(groups.buckets.map(\.id)) == [dev.id, ops.id, PlanProjection.unassigned])
        #expect(groups.buckets.allSatisfy { $0.count == 0 })
        filter.showCancelled = true
        let visible = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter)
        #expect(visible.rows == [closed] && visible.stats.cancelled == 1 && visible.stats.total == 0)
        #expect(visible.buckets.allSatisfy { $0.count == 1 })
    }

    @Test func hidingTheLastMatchDoesNotBroadenCalendarOrExport() throws {
        let monday = try date(2026, 12, 14)
        let task = PlanItem(title: "撤回", status: .cancelled, planned: monday, key: key,
                            libraryName: dev.name, project: dev, tags: [dev, ops])
        let other = PlanItem(title: "其他项目", planned: monday, project: urgent, tags: [urgent])
        let dropped = PlanItem(title: "其他取消", status: .cancelled, planned: monday, tags: [urgent])
        let items = [task, other, dropped]
        for group in PlanGroup.allCases {
            let identity = group == .library ? key.library.uuidString : dev.id
            var filter = PlanFilter(focus: monday, selected: [identity], showCancelled: true)
            let prefs = PlanPreferences(group: group)
            let full = try PlanProjection.make(items: items, preferences: prefs, filter: filter)
            #expect(full.rows == [task])
            filter.showCancelled = false
            let page = try PlanProjection.make(items: items, preferences: prefs, filter: filter)
            #expect(page.selected == filter.selected && page.rows.isEmpty && page.count == 1)
            #expect(page.hiddenCancelled == 1 && !page.stats.hasReportRows)
            let empty = try #require(page.buckets.first { $0.id == identity })
            let expected = group == .project ? dev.fullName : dev.name
            #expect(empty.count == .zero && empty.label == expected)
            #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: filter, group: group) }
            let removed = try PlanProjection.make(items: [other], preferences: prefs, filter: filter)
            #expect(removed.selected == filter.selected && removed.rows.isEmpty)
            #expect(removed.buckets.contains { $0.id == identity && $0.count == .zero })
            filter.showCancelled = true
            let restored = try PlanProjection.make(items: items, preferences: prefs, filter: filter)
            let report = try PlanReport.make(page: restored, filter: filter, group: group)
            #expect(restored.rows == [task] && !report.body.contains(other.title))
        }
    }

    @Test func multiSelectionSurvivesEmptyWeeksAndCountsOnlyMatchingHiddenTasksOnce() throws {
        let monday = try date(2026, 12, 14), next = try date(2026, 12, 21)
        let first = PlanItem(title: "本周", planned: monday, tags: [dev])
        let second = PlanItem(title: "已撤回", status: .cancelled, planned: monday, tags: [dev, ops])
        let third = PlanItem(title: "下周", planned: next, tags: [ops])
        let other = PlanItem(title: "无关", planned: next, tags: [urgent])
        let items = [first, second, third, other]
        var filter = PlanFilter(focus: monday, selected: [dev.id, ops.id])
        let page = try PlanProjection.make(items: items, preferences: .init(), filter: filter)
        #expect(page.selected == filter.selected && page.rows == [first] && page.hiddenCancelled == 1)
        filter.focus = next
        let later = try PlanProjection.make(items: items, preferences: .init(), filter: filter)
        #expect(later.selected == filter.selected && later.rows == [third])
        let report = try PlanReport.make(page: later, filter: filter, group: .tag)
        #expect(!report.body.contains(other.title))
        filter.selected.removeAll()
        let all = try PlanProjection.make(items: items, preferences: .init(), filter: filter)
        #expect(all.count == all.rows.count && all.rows.contains(other))
    }

    @Test func multiTagSelectionIsAUnionAndHidingATagKeepsItsTasks() throws {
        let day = try date(2026, 12, 9)
        let shared = PlanItem(title: "修复", planned: day, tags: [dev, ops])
        let own = PlanItem(title: "值班", planned: day, tags: [ops])
        let another = PlanItem(title: "加急", planned: day, tags: [urgent])
        let untagged = PlanItem(title: "待分类", planned: day)
        let rows = [shared, own, another, untagged]
        let selected = PlanFilter(focus: day, selected: [dev.id, ops.id])
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: selected)
        #expect(page.count == 4 && page.stats.total == 2)
        #expect(Set(page.rows.map(\.id)) == [shared.id, own.id])
        #expect(page.buckets.first { $0.id == dev.id }?.count == 1)
        #expect(page.buckets.first { $0.id == ops.id }?.count == 2)
        #expect(page.buckets.first { $0.id == PlanProjection.unassigned }?.count == 1)
        let hidden = PlanPreferences(hidden: [dev.id, ops.id])
        let visible = try PlanProjection.make(items: rows, preferences: hidden, filter: selected)
        #expect(visible.selected.isEmpty && visible.stats.total == rows.count)
        #expect(Set(visible.buckets.map(\.id)) == [urgent.id, PlanProjection.unassigned])
        #expect(visible.buckets.first { $0.id == PlanProjection.unassigned }?.count == 1)
    }

    @Test("未使用的目录标签可在空周选择，且不会改变快捷栏、任务或统计")
    func catalogTagsCanBeSelectedWithoutTasks() throws {
        let parent = PlanFacet(id: "work", path: ["工作"])
        let directory = [parent, dev, ops]
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:],
                                  tags: directory, plannedDates: [:], displayOnly: [])
        let day = try date(2026, 12, 10)
        var filter = PlanFilter(focus: day)
        let empty = try PlanProjection.make(items: [], preferences: .init(), filter: filter, catalog: catalog)
        #expect(empty.buckets.isEmpty && empty.count == .zero && empty.stats.total == .zero)
        #expect(Set(empty.tree.tags) == Set(directory))
        #expect(Set(empty.chooserBuckets.map(\.id)) == Set(directory.map(\.id)))
        #expect(empty.chooserBuckets.allSatisfy { $0.count == .zero })
        let rows = [PlanItem(title: "其他工作", planned: day, tags: [urgent])]
        filter.selected = [ops.id]
        let selected = try PlanProjection.make(items: rows, preferences: .init(), filter: filter, catalog: catalog)
        let choice = try #require(selected.buckets.first { $0.id == ops.id })
        #expect(choice.path == ops.fullName && choice.label == ops.name && choice.count == .zero)
        #expect(selected.selected == filter.selected && selected.count == 1)
        #expect(selected.rows.isEmpty && selected.stats.total == .zero)
        filter.source = .omniFocus
        let remote = try PlanProjection.make(items: rows, preferences: .init(), filter: filter, catalog: catalog)
        #expect(Set(remote.chooserBuckets.map(\.id)) == Set(directory.map(\.id)))
        filter.source = .local
        filter.selected = []
        let local = try PlanProjection.make(items: rows, preferences: .init(), filter: filter, catalog: catalog)
        #expect(local.chooserBuckets.map(\.id) == [urgent.id])
    }

    @Test("直接传入无效目录时拒绝重复标识、重复路径、非法标识及缺失父级")
    func invalidDirectoryDoesNotGetSilentlyMerged() throws {
        let duplicateID = PlanFacet(id: urgent.id, path: ["不同路径"])
        let duplicatePath = PlanFacet(id: "other", path: urgent.path)
        let malformed = PlanFacet(id: "invalid/id", path: ["异常"])
        for tags in [[urgent, duplicateID], [urgent, duplicatePath], [malformed], [dev]] {
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:],
                                      tags: tags, plannedDates: [:], displayOnly: [])
            #expect(throws: Problem.self) {
                try PlanProjection.make(items: [], preferences: .init(), filter: .init(), catalog: catalog)
            }
        }
    }

    @Test("标签按标识合并，目录路径优先并保留隐藏、置顶、折叠和旧版回退")
    func catalogTagVisibilityAndLocalEditorShareIdentities() throws {
        let parent = PlanFacet(id: "work", path: ["工作"])
        let old = PlanFacet(id: dev.id, path: ["旧标签"])
        let directory = [parent, dev, ops]
        var catalog = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:],
                                  tags: directory, plannedDates: [:], displayOnly: [])
        let day = try date(2026, 12, 10)
        let rows = [PlanItem(title: "同步前的本地任务", planned: day, tags: [old, parent, urgent])]
        let filter = PlanFilter(focus: day)
        var preferences = PlanPreferences(pinned: [ops.id], hidden: [parent.id])
        let page = try PlanProjection.make(items: rows, preferences: preferences, filter: filter, catalog: catalog)
        #expect(Set(page.tree.tags) == Set(directory + [urgent]))
        #expect(Set(page.buckets.map(\.id)) == [dev.id, urgent.id])
        #expect(page.chooserBuckets.first?.id == ops.id && page.chooserBuckets.first?.pinned == true)
        #expect(!page.chooserBuckets.contains { $0.id == parent.id })
        #expect(page.buckets.first { $0.id == dev.id }?.path == dev.fullName)
        preferences.hideEmpty = false
        let shown = try PlanProjection.make(items: rows, preferences: preferences, filter: filter, catalog: catalog)
        #expect(shown.buckets.first?.id == ops.id && shown.buckets.first?.count == .zero)
        let branch = try #require(page.tree.parent[ops.id])
        preferences.hidden.removeAll()
        preferences.collapsed = [branch]
        let folded = try PlanProjection.make(items: rows, preferences: preferences, filter: filter, catalog: catalog)
        #expect(Set(folded.chooserBuckets.map(\.id)) == [branch, urgent.id])
        #expect(folded.buckets.first { $0.id == branch }?.count == 1)
        var form = PlanForm(PlanItem(title: "本地任务"), choices: rows, catalogTags: directory)
        #expect(form.labels == page.tree.tags)
        form.tags = ops.fullName
        #expect(try form.checked().tags == [ops])
        catalog.tags = nil
        catalog.plannedDates = nil
        catalog.displayOnly = nil
        let legacy = try PlanProjection.make(items: rows, preferences: .init(), filter: filter, catalog: catalog)
        #expect(Set(legacy.tree.tags) == Set(rows.flatMap(\.tags)))
        #expect(legacy.tree.tags == PlanForm(rows[0], choices: rows).labels)
    }

    @Test func pinnedOrderingAndCollapsedSubtreeCountDistinctTasksByID() throws {
        let day = try date(2026, 12, 10)
        let nested = PlanFacet(id: "child", path: ["工作", "运维", "值班"])
        let outside = PlanFacet(id: "off_week", path: ["学习"])
        let rows = [
            PlanItem(title: "联调", planned: day, tags: [dev, ops, nested]),
            PlanItem(title: "部署", planned: day, tags: [ops]),
            PlanItem(title: "临时工作", planned: day, tags: [urgent]),
            PlanItem(title: "下周", planned: try date(2026, 12, 14), tags: [outside])
        ]
        var preferences = PlanPreferences(pinned: [urgent.id, dev.id])
        var filter = PlanFilter(focus: day)
        let expanded = try PlanProjection.make(items: rows, preferences: preferences, filter: filter)
        #expect(Array(expanded.buckets.prefix(2).map(\.id)) == [urgent.id, dev.id])
        #expect(!expanded.buckets.contains { $0.id == outside.id })
        let root = try #require(expanded.tree.branches.first { $0.label == "工作" })
        #expect(Set(root.children.map(\.id)) == [dev.id, ops.id, nested.id])
        preferences.collapsed = [root.id]
        preferences.hideEmpty = false
        filter.selected = [root.id]
        let folded = try PlanProjection.make(items: rows, preferences: preferences, filter: filter)
        #expect(folded.buckets.first { $0.id == root.id }?.count == 2)
        #expect(folded.buckets.first { $0.id == outside.id }?.count == 0)
        #expect(!folded.buckets.contains { $0.id == nested.id || $0.id == ops.id || $0.id == dev.id })
        #expect(folded.stats.total == 2 && folded.rows.count == 2)
    }

    @Test func projectAndLibraryGroupingResolveStableIDsAndExplicitUnassignedBuckets() throws {
        let day = try date(2026, 12, 13)
        let first = PlanFacet(id: "p1", path: ["工作", "交付"])
        let second = PlanFacet(id: "p2", path: ["个人", "交付"])
        let offline = EntryKey(library: UUID(), document: UUID())
        let rows = [
            PlanItem(title: "交付", planned: day, key: key, libraryName: "旧名称", project: first),
            PlanItem(title: "交付", planned: day, key: offline, libraryName: "离线库", project: second),
            PlanItem(title: "无关联", planned: day)
        ]
        let filter = PlanFilter(focus: day, selected: [PlanProjection.unassigned])
        let projects = try PlanProjection.make(items: rows, preferences: .init(group: .project), filter: filter)
        #expect(projects.rows.map(\.title) == ["无关联"])
        #expect(projects.buckets.first { $0.id == first.id }?.path == first.fullName)
        #expect(projects.buckets.first { $0.id == second.id }?.path == second.fullName)
        #expect(projects.buckets.first { $0.id == PlanProjection.unassigned }?.label == PlanGroup.project.unassigned)
        let libraries = try PlanProjection.make(items: rows, preferences: .init(group: .library),
                                                 filter: filter, libraries: [key.library: "新名称"])
        #expect(libraries.rows.map(\.title) == ["无关联"])
        #expect(libraries.buckets.first { $0.id == key.library.uuidString }?.label == "新名称")
        #expect(libraries.buckets.first { $0.id == offline.library.uuidString }?.label == "离线库")
        #expect(libraries.buckets.first { $0.id == PlanProjection.unassigned }?.label == PlanGroup.library.unassigned)
    }

    @Test func crossYearWeekBeginsMondayAndHasExclusiveEnd() throws {
        let focus = try date(2027, 1, 1, hour: 12)
        let first = try date(2026, 12, 28)
        let last = try date(2027, 1, 3)
        let end = try date(2027, 1, 4)
        let filter = PlanFilter(focus: focus)
        #expect(filter.interval.start == first && filter.interval.end == end)
        #expect(filter.dates.count == PlanPolicy.weekDays)
        #expect(filter.dates.first == first && filter.dates.last == last)
        #expect(filter.title.contains("2026") && filter.title.contains("2027"))
        let shifted = try #require(filter.shifting(1))
        #expect(PlanFilter(focus: shifted).interval.start == end)
        let rows = [PlanItem(title: "周一", planned: first), PlanItem(title: "周日", planned: last),
                    PlanItem(title: "下周", planned: end)]
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(page.rows.map(\.title) == ["周一", "周日"])
        #expect(PlanFilter(focus: PlanPolicy.earliest).shifting(-1) == nil)
        #expect(PlanFilter(focus: PlanPolicy.latest).shifting(1) == nil)
    }

    @Test func monthGridContainsWholeWeeksButCountsOnlyTheSelectedMonth() throws {
        for (year, month, length) in [(2021, 2, 28), (2024, 2, 35), (2026, 8, 42)] {
            let day = try date(year, month, 1)
            let filter = PlanFilter(scope: .month, focus: day)
            let dates = filter.dates
            let start = try #require(dates.first)
            let end = try #require(dates.last)
            #expect(dates.count == length && Set(dates).count == length)
            #expect(calendar.component(.weekday, from: start) == PlanPolicy.monday)
            #expect(calendar.component(.weekday, from: end) == 1)
            let monthEnd = try #require(calendar.date(byAdding: .day, value: -1, to: filter.interval.end))
            #expect(start <= filter.interval.start && end >= monthEnd)
        }
        let first = try date(2026, 8, 1)
        let filter = PlanFilter(scope: .month, focus: first)
        let rows = [
            PlanItem(title: "上月", planned: try date(2026, 7, 31)),
            PlanItem(title: "本月", planned: first),
            PlanItem(title: "下月", planned: try date(2026, 9, 1))
        ]
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(page.days.count == PlanPolicy.maxGrid && page.count == 1)
        #expect(page.rows.map(\.title) == ["本月"])
        #expect(page.days.first?.items.isEmpty == true && page.days.last?.items.isEmpty == true)
    }

    @Test func reviewReturnsToOriginalDayAndDoesNotMoveTheOnTimeGoal() throws {
        let original = try date(2026, 12, 13)
        let moved = try date(2026, 12, 14)
        let item = PlanItem(title: "跨周", status: .done, planned: moved, original: original,
                            completed: moved, moves: [.init(from: original, to: moved, reason: "维护", at: original)])
        func projection(_ scope: PlanScope, _ focus: Date) throws -> PlanProjection {
            try PlanProjection.make(items: [item], preferences: .init(), filter: .init(scope: scope, focus: focus))
        }
        let review = try projection(.review, original)
        let current = try projection(.week, moved)
        #expect(review.days.last?.items == [item])
        #expect(current.days.first?.items == [item])
        #expect(review.stats.postponed == 1 && review.stats.onTime == 0 && review.stats.late == 1)
        #expect(try projection(.week, original).rows.isEmpty)
        #expect(try projection(.review, moved).rows.isEmpty)
    }

    @Test func reviewDrillDownKeepsMovedItemsBeyondWeekPreviewAndExcludesIncomingOnes() throws {
        let original = try date(2026, 12, 13)
        let moved = try date(2026, 12, 14)
        var rows = (0...PlanCalendarLayout.weekPreview).map {
            PlanItem(title: "改到下周 \($0)", planned: moved, original: original)
        }
        let incoming = PlanItem(title: "提前处理", planned: original, original: moved)
        rows.append(incoming)
        var filter = PlanFilter(scope: .review, focus: original)
        filter.selectDay(original)
        #expect(filter.isDailyReview && filter.dates == [original] && filter.shifting(1) == moved)
        let review = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(review.rows.count == PlanCalendarLayout.weekPreview + 1)
        #expect(!review.rows.contains(incoming))
        filter.reviewDay = false
        #expect(filter.dates.count == PlanPolicy.weekDays)
        filter.scope = .week
        filter.selectDay(original)
        let regular = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(regular.rows == [incoming] && filter.scope == .day)
        filter.selectDay(.distantFuture)
        #expect(filter.focus == original)
    }

    @Test func unscheduledTasksAreNotScheduledByDueDateAndUnknownTimesStayUnknown() throws {
        let today = try date(2026, 12, 7, hour: 12)
        let scheduled = PlanItem(title: "本地", planned: today)
        let due = PlanItem(title: "收件箱", origin: .omniFocus, due: today, remoteID: "inbox")
        let unknown = PlanItem(title: "未提供完成时间", origin: .omniFocus, status: .done,
                               planned: today, remoteID: "unknown")
        let missing = PlanItem(title: "已失联", origin: .omniFocus, status: .done, planned: today,
                               completed: today, remoteID: "missing", missing: true)
        let rows = [scheduled, due, unknown, missing]
        let filter = PlanFilter(scope: .unscheduled, focus: today)
        let inbox = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(inbox.days.count == 1 && inbox.rows == [due])
        let remote = PlanFilter(scope: .day, focus: today, source: .omniFocus)
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: remote)
        #expect(page.rows == [unknown] && page.count == 1)
        #expect(page.stats.total == 1 && page.stats.finished == 1 && page.stats.missing == .zero)
        #expect(page.stats.onTime == 0 && page.stats.late == 0 && page.stats.unknownTime == 1)
    }

    @Test func preferencesRoundTripAndInvalidPreferencesFailBeforeGrouping() throws {
        #expect(PlanPreferences().group == .tag)
        for group in PlanGroup.allCases {
            let preference = PlanPreferences(group: group, pinned: [dev.id], hidden: [urgent.id],
                                             collapsed: ["tree_work"], hideEmpty: false)
            let bytes = try JSONEncoder().encode(preference)
            let restored = try JSONDecoder().decode(PlanPreferences.self, from: bytes)
            try restored.validate()
            #expect(preference == restored)
        }
        let invalid: [PlanPreferences] = [
            .init(pinned: [dev.id, dev.id]), .init(pinned: [dev.id], hidden: [dev.id]),
            .init(hidden: [""]), .init(collapsed: ["a/b"]),
            .init(pinned: (0...PlanPolicy.maxPreferences).map(String.init))
        ]
        for preference in invalid {
            #expect(throws: Problem.self) {
                try PlanProjection.make(items: [], preferences: preference, filter: .init())
            }
        }
        let nonFinite = PlanFilter(focus: Date(timeIntervalSince1970: .nan))
        #expect(throws: Problem.self) {
            try PlanProjection.make(items: [], preferences: .init(), filter: nonFinite)
        }
    }
}
