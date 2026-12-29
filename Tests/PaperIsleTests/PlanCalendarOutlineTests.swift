import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct PlanCalendarOutlineTests {
    private enum Example {
        static let monday = "2026-12-14"
        static let root = "guide", first = "contents", group = "edit", child = "images", last = "references"
        static let names = [root, first, group, child, last]
        static let links = [first: root, group: root, child: group, last: group]
        static let catalog = OmniCatalog(folders: [], projects: [], taskIDs: names, parents: links)
        static let tag = PlanFacet(id: "reading", path: ["试读"])
        static func tasks(_ date: Date) -> [PlanItem] {
            names.map { PlanItem(title: $0, origin: .omniFocus, planned: $0 == root ? date : nil, remoteID: $0) }
        }
    }

    private typealias S = Example
    private func project(_ tasks: [PlanItem], _ filter: PlanFilter, prefs: PlanPreferences = .init()) throws -> PlanProjection {
        try PlanProjection.make(items: tasks.reversed(), preferences: prefs, filter: filter, catalog: S.catalog)
    }

    @Test(arguments: [PlanScope.day, .week])
    func onlyParentHasADate(_ scope: PlanScope) throws {
        let date = try WeekPolicy.decode(S.monday)
        let tasks = S.tasks(date)
        let filter = PlanFilter(scope: scope, focus: date)
        let page = try project(tasks, filter)
        let day = try #require(page.days.first)
        let rows = day.outline.rows
        #expect(rows.map(\.item) == tasks)
        #expect(rows.map(\.depth) == [0, 1, 1, 2, 2])
        #expect(rows.map(\.childCount) == [2, 0, 2, 0, 0])
        #expect(rows.map(\.isContext) == [false, true, true, true, true])
        #expect(rows.dropFirst().allSatisfy { $0.schedule?.day == date && $0.schedule?.clockLabel == "随上级" })
        #expect(rows.dropFirst().allSatisfy { $0.item.planned == nil && $0.item.moves.isEmpty })
        #expect(page.rows == [tasks[0]] && day.items == page.rows && page.count == 1)
        #expect(page.stats.total == 1 && day.stats.total == 1 && page.buckets.first?.count == 1)
        let before = try PlanProjection.make(items: tasks, preferences: .init(), filter: filter)
        let report = try PlanReport.make(page: page, filter: filter, group: .tag)
        let baseline = try PlanReport.make(page: before, filter: filter, group: .tag)
        #expect(report.markdown == baseline.markdown)
        #expect(before.days.first?.outline.rows.count == 1)
    }

    @Test func foldingOneBranchLeavesSiblingsAndOtherRootsVisible() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        let other = PlanItem(title: "独立计划", planned: date)
        tasks.append(other)
        let page = try project(tasks, PlanFilter(scope: .day, focus: date))
        let outline = try #require(page.days.first?.outline)
        let group = tasks[2], parent = tasks[0]
        let visible = outline.visible(collapsed: [group.id])
        let descendant = try #require(tasks.first { $0.remoteID == S.child })
        #expect(outline.hides(descendant.id, collapsing: group.id))
        #expect(outline.hides(descendant.id, collapsing: parent.id))
        #expect(!outline.hides(group.id, collapsing: group.id))
        #expect(!outline.hides(other.id, collapsing: parent.id))
        #expect(!outline.hides(nil, collapsing: group.id))
        #expect(Set(visible.map(\.id)) == [parent.id, tasks[1].id, group.id, other.id])
        #expect(Set(outline.visible(collapsed: [group.id, parent.id]).map(\.id)) == [parent.id, other.id])
        #expect(outline.visible(collapsed: []).count == tasks.count)
        #expect(page.stats.total == 2)
    }

    @Test func sameDayTasksAppearOnceAndDifferentDaysBreakTheChain() throws {
        let date = try WeekPolicy.decode(S.monday)
        let next = PlanFilter(scope: .day, focus: date).interval.end
        var tasks = S.tasks(date)
        tasks[1].planned = date
        tasks[1].status = .done
        tasks[1].completed = date
        tasks[2].planned = next
        tasks[3].planned = date
        let page = try project(tasks, .init(scope: .week, focus: date))
        let monday = try #require(page.days.first { $0.date == date })
        let tuesday = try #require(page.days.first { $0.date == next })
        let rows = page.days.flatMap(\.outline.rows)
        #expect(rows.count == tasks.count && Set(rows.map(\.id)) == Set(tasks.map(\.id)))
        #expect(monday.outline.rows.first(where: { $0.id == tasks[1].id })?.depth == 1)
        #expect(monday.outline.rows.first(where: { $0.id == tasks[3].id })?.depth == 0)
        #expect(tuesday.outline.rows.map(\.item) == [tasks[2], tasks[4]])
        #expect(page.stats.total == 4 && page.stats.finished == 1 && page.stats.rate == "25%")
        #expect(monday.stats.total == 3 && tuesday.stats.total == 1)
    }

    @Test func scheduledGrandchildUnderUndatedGroupIsNotDuplicated() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        tasks[4].planned = date
        tasks[4].status = .doing
        let page = try project(tasks, .init(scope: .day, focus: date))
        let outline = try #require(page.days.first?.outline)
        #expect(outline.rows.map(\.item) == tasks)
        #expect(outline.rows.last?.depth == 2 && outline.rows.last?.isContext == false)
        #expect(page.stats.total == 2 && page.stats.running == 1)
    }

    @Test func tagAndSourceRestrictionsNeverExposeAnExcludedBranch() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        for index in [0, 1, 3, 4] { tasks[index].tags = [S.tag] }
        tasks[3].planned = date
        let filter = PlanFilter(scope: .day, focus: date, source: .omniFocus, selected: [S.tag.id])
        let page = try project(tasks, filter)
        let day = try #require(page.days.first)
        #expect(Set(day.outline.rows.map(\.item.title)) == [S.root, S.first, S.child])
        #expect(day.outline.rows.filter { $0.depth == .zero }.count == 2)
        #expect(page.buckets.first?.count == 2)
        let local = try project(tasks, .init(scope: .week, focus: date, source: .local))
        #expect(local.days.flatMap(\.outline.rows).isEmpty)
    }

    @Test func cancellationVisibilityAndCompletionDoNotChangeCalendarTotals() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        tasks[2].status = .cancelled
        tasks[4].status = .done
        tasks[4].completed = date
        var filter = PlanFilter(scope: .week, focus: date)
        let hidden = try project(tasks, filter)
        #expect(hidden.days.flatMap(\.outline.rows).map(\.depth) == [0, 1, 1, 1])
        filter.showCancelled = true
        let all = try project(tasks, filter)
        #expect(all.days.flatMap(\.outline.rows).map(\.item) == tasks)
        #expect(hidden.stats == all.stats && all.stats.total == 1 && all.stats.finished == 0)
    }

    @Test func unscheduledExcludesFollowersAndReviewsAndMonthKeepOnlyAssignments() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        let unscheduled = PlanFilter(scope: .unscheduled, focus: date)
        let queue = try project(tasks, unscheduled)
        #expect(queue.rows.isEmpty && queue.count == 0)
        for scope in [PlanScope.month, .review] {
            let page = try project(tasks, .init(scope: scope, focus: date))
            #expect(page.days.flatMap(\.outline.rows).map(\.item) == [tasks[0]])
        }
        tasks[0].planned = nil
        tasks[0].due = date
        let rows = try project(tasks, unscheduled).days.flatMap(\.outline.rows)
        #expect(rows.map(\.item) == tasks)
        #expect(rows.allSatisfy { !$0.isContext && $0.schedule == nil })
        #expect(rows.filter { $0.depth == 2 }.map(\.item) == Array(tasks.suffix(2)))
    }

    @Test func inheritedClockFollowsChangesWithoutModifyingTheChild() throws {
        let calendar = PlanPolicy.calendar
        let date = try WeekPolicy.decode(S.monday)
        let morning = try #require(calendar.date(bySettingHour: 9, minute: 15, second: 0, of: date))
        let afternoon = try #require(calendar.date(bySettingHour: 14, minute: 30, second: 0, of: date))
        let next = PlanFilter(scope: .day, focus: date).interval.end
        var tasks = S.tasks(date)
        tasks[0].remotePlan = date
        var catalog = S.catalog
        catalog.tags = []
        catalog.displayOnly = []
        catalog.plannedDates = [S.root: morning]
        func outline() throws -> [PlanCalendarOutline.Row] {
            try PlanProjection.make(items: tasks.reversed(), preferences: .init(),
                                    filter: .init(focus: date), catalog: catalog).days.flatMap(\.outline.rows)
        }
        let initial = try outline()
        #expect(initial.first?.schedule?.time == morning)
        #expect(initial.dropFirst().allSatisfy { $0.schedule?.time == morning && $0.schedule?.inherited == true })
        catalog.plannedDates?[S.root] = afternoon
        #expect(try outline().last?.schedule?.time == afternoon)
        tasks[2].planned = next
        let split = try outline()
        #expect(split.last?.schedule?.day == next && split.last?.schedule?.time == nil)
        #expect(split.first(where: { $0.item == tasks[1] })?.schedule?.time == afternoon)
        #expect(tasks.last?.planned == nil && tasks.last?.remotePlan == nil && tasks.last?.moves.isEmpty == true)
        tasks[2].planned = nil
        tasks[2].remotePlan = date
        catalog.plannedDates?[S.group] = morning
        let cleared = try outline()
        #expect(cleared.suffix(3).allSatisfy { $0.schedule == nil })
        tasks[2].remotePlan = nil
        catalog.plannedDates?[S.group] = nil
        tasks[2].status = .cancelled
        let hidden = try outline()
        #expect(hidden.suffix(2).allSatisfy { $0.schedule == nil })
    }

    @Test func locatingSavedChildUsesNearestDayAndRevealsTheOutline() throws {
        let date = try WeekPolicy.decode(S.monday)
        var tasks = S.tasks(date)
        for scope in [PlanScope.unscheduled, .review, .month, .day, .week] {
            var filter = PlanFilter(scope: scope, source: .local, selected: [S.tag.id])
            filter.revealSchedule(of: tasks[3], catalog: S.catalog, items: tasks)
            #expect(filter.focus == date && filter.scope == (scope == .day ? .day : .week))
            #expect(filter.source == nil && filter.selected.isEmpty)
        }
        var filter = PlanFilter(scope: .month)
        tasks[0].planned = nil
        filter.revealSchedule(of: tasks[3], catalog: S.catalog, items: tasks)
        #expect(filter.scope == .unscheduled)
    }

    @Test func longestValidChainSpansPreviewLimitWithoutDroppingScheduledRoots() throws {
        let date = try WeekPolicy.decode(S.monday)
        let depth = PlanPolicy.maxDepth
        let names = (0..<(PlanCalendarLayout.weekPreview + depth)).map { "step\($0)" }
        let rows = names.enumerated().map { index, id in
            PlanItem(title: id, origin: .omniFocus, planned: index == .zero || index >= depth ? date : nil, remoteID: id)
        }
        let parents = Dictionary(uniqueKeysWithValues: (1..<depth).map { (names[$0], names[$0 - 1]) })
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: names, parents: parents)
        let page = try PlanProjection.make(items: rows, preferences: .init(), filter: .init(focus: date), catalog: catalog)
        let outline = try #require(page.days.first?.outline)
        #expect(outline.rows.count == rows.count)
        #expect(outline.rows.map(\.depth).max() == depth - 1)
        #expect(outline.visible(collapsed: [rows[0].id]).count == page.rows.count)
        #expect(page.rows.count == rows.count - depth + 1)
    }

    @Test func projectFiltersAndDisabledExtensionLeaveExistingProjectionIntact() throws {
        let date = try WeekPolicy.decode(S.monday)
        let tasks = S.tasks(date)
        let filter = PlanFilter(scope: .day, focus: date, selected: [PlanProjection.unassigned])
        let prefs = PlanPreferences(group: .project)
        let page = try project(tasks, filter, prefs: prefs)
        let old = try PlanProjection.make(items: tasks, preferences: prefs, filter: filter)
        #expect(old.days.flatMap(\.outline.rows).map(\.item) == old.rows)
        #expect(page.rows == old.rows && page.stats == old.stats && page.selected == old.selected)
        #expect(page.days.flatMap(\.outline.rows).map(\.item) == tasks)
        let unavailable = try project(tasks, .init(scope: .day, focus: date, selected: ["other"]), prefs: prefs)
        #expect(unavailable.days.flatMap(\.outline.rows).isEmpty)
    }

    @MainActor @Test func refreshReparentsAndRemovesStaleChildrenWithoutChangingLocalScheduling() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let date = try WeekPolicy.decode(S.monday)
        let filter = PlanFilter(scope: .day, focus: date)
        let records = S.names.map { id in
            OmniPlanRecord(id: id, title: id, project: nil, tags: [], planned: id == S.root ? date : nil,
                           due: nil, completed: nil, status: .open)
        }
        try store.mergeSnapshot(.init(items: records, catalog: S.catalog), links: [])
        func display() throws -> [PlanCalendarOutline.Row] {
            try PlanProjection.make(items: store.items, preferences: store.preferences,
                                    filter: filter, catalog: store.catalog).days.flatMap(\.outline.rows)
        }
        let first = try display()
        #expect(first.map(\.item.title) == S.names)
        var child = try #require(first.last?.item)
        let original = child
        child.planned = PlanFilter(scope: .day, focus: date).interval.end
        try store.save(child, replacing: original)
        #expect(try display().count == 4)
        let remaining = records.filter { $0.id != S.first }
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: remaining.map(\.id),
                                  parents: [S.group: S.root, S.child: S.root, S.last: S.group])
        try store.mergeSnapshot(.init(items: remaining, catalog: catalog), links: [])
        store.reload()
        let after = try display()
        #expect(after.map(\.item.title) == [S.root, S.group, S.child])
        #expect(after.map(\.depth) == [0, 1, 1])
        #expect(store.items.first(where: { $0.id == original.id })?.planned == child.planned)
    }
}
