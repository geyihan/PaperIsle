import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 实际完成日报")
struct WorkDayTests {
    private enum Sample {
        static let year = 2024, month = 3, second: TimeInterval = 1
        static let folder = OmniCatalog.Folder(id: "folder", name: "东区", parentID: nil)
        static let project = OmniCatalog.Project(id: "primary", name: "试点", folderID: folder.id)
        static let other = OmniCatalog.Project(id: "another", name: project.name, folderID: folder.id)
        static let main = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let twin = PlanFacet(id: other.id, path: main.path)
        static let group = PlanFacet(id: "group", path: ["工作"])
        static let tag = PlanFacet(id: "tag", path: group.path + ["打样"])
        static let parent = "parent", query = "只查父任务", absent = "gone"
        static let series = "cycle", first = "cycle.1", secondID = "cycle.2"
        static let moved = "moved", cleared = "cleared", deferred = "deferred"
        static let invalidDate = Date(timeIntervalSinceReferenceDate: .nan)

        static func day(_ number: Int) throws -> Date {
            let parts = DateComponents(year: year, month: month, day: number)
            return try #require(PlanPolicy.calendar.date(from: parts))
        }

        static func task(_ id: String, _ status: PlanStatus = .todo, planned: Date? = nil,
                         completed: Date? = nil, due: Date? = nil, project: PlanFacet? = nil,
                         tags: [PlanFacet] = [], remote: Date? = nil, missing: Bool = false) -> PlanItem {
            PlanItem(title: id, origin: .omniFocus, status: status, planned: planned, completed: completed,
                     due: due, project: project, tags: tags, remoteID: id, missing: missing, remotePlan: remote)
        }

        static func catalog(_ items: [PlanItem], parents: [String: String] = [:],
                            times: [String: Date] = [:]) -> OmniCatalog {
            let live = items.filter { $0.origin == .omniFocus && !$0.missing }
            return OmniCatalog(folders: [folder], projects: [project, other], taskIDs: live.compactMap(\.remoteID),
                               parents: parents, tags: [group, tag], plannedDates: times, displayOnly: [])
        }
    }
    private typealias S = Sample
    private let friday: Date, saturday: Date, sunday: Date, monday: Date, tuesday: Date

    init() throws {
        friday = try S.day(1)
        saturday = try S.day(2)
        sunday = try S.day(3)
        monday = try S.day(4)
        tuesday = try S.day(5)
    }

    private func report(_ items: [PlanItem], catalog: OmniCatalog? = nil, filter: OmniTodayIndex.Filter = .init(),
                        date: Date? = nil, now: Date? = nil) throws -> WorkDay {
        try WorkDay.make(items: items, catalog: catalog ?? S.catalog(items), filter: filter,
                         date: date ?? friday, now: now ?? friday)
    }

    @Test func actualCompletionMatchesTodayIncludingUnscheduledAndCrossDayTasks() throws {
        let before = friday.addingTimeInterval(-S.second), last = saturday.addingTimeInterval(-S.second)
        var extra = S.task("extra", .done, completed: last)
        extra.extra = true
        let early = S.task("early", .done, planned: monday, completed: friday)
        let late = S.task("late", .done, planned: before, completed: last, due: before)
        let items = [early, extra, late,
                     S.task("old", .done, planned: friday, completed: before),
                     S.task("next", .done, planned: friday, completed: saturday),
                     S.task("unknown", .done, planned: friday, due: before),
                     S.task("missing", .done, completed: friday, missing: true),
                     S.task("cancelled", .cancelled, planned: friday),
                     PlanItem(title: "本机记录", status: .done, completed: friday)]
        let catalog = S.catalog(items)
        let day = try report(items.reversed(), catalog: catalog, date: last, now: last)
        let earlyReport = try report(items, catalog: catalog, now: friday)
        #expect(earlyReport.completed == [early])
        let today = try OmniTodayIndex(catalog: catalog, items: items).page(now: friday)
        #expect(day.date == friday && day.nextDate == monday)
        #expect(day.completed == today.rows(in: .completed).map(\.item))
        #expect(day.completed == [extra, late, early])
        #expect(day.upcoming.isEmpty)
    }

    @Test func nextWorkdayUsesLocalScheduleEvenWhenDeadlineWinsTheGroup() throws {
        let last = tuesday.addingTimeInterval(-S.second)
        let overdue = S.task("late", .doing, planned: last, due: friday)
        let deadline = S.task("due", planned: monday, due: last)
        let moved = S.task(S.moved, planned: monday, remote: friday)
        let items = [moved, deadline, overdue,
                     S.task(S.cleared, due: monday, remote: monday),
                     S.task(S.deferred, planned: tuesday, due: monday, remote: monday),
                     S.task("weekend", planned: sunday, due: friday),
                     S.task("done", .done, planned: monday, completed: monday),
                     S.task("missing", planned: monday, missing: true),
                     S.task("cancelled", .cancelled, planned: monday),
                     PlanItem(title: "本机记录", planned: monday)]
        let catalog = S.catalog(items, times: [S.moved: friday, S.cleared: monday, S.deferred: monday])
        for date in [friday, saturday, sunday] {
            let day = try report(items, catalog: catalog, date: date, now: tuesday)
            #expect(day.nextDate == monday)
            #expect(day.upcoming == [overdue, deadline, moved])
        }
        let weekday = try report(items, catalog: catalog, date: monday, now: tuesday)
        #expect(weekday.nextDate == tuesday)
        #expect(weekday.upcoming.compactMap(\.remoteID) == [S.deferred])
    }

    @Test func sharedFiltersUseIdentifiersAndParentTitleWithoutPublishingSearchText() throws {
        var parent = S.task(S.parent, project: S.main)
        parent.title = S.query
        let done = S.task("done", .done, completed: friday, project: S.main, tags: [S.tag])
        let plan = S.task("plan", planned: monday, project: S.main, tags: [S.tag])
        var twin = S.task("twin", .done, completed: friday, project: S.twin, tags: [S.tag])
        twin.title = parent.title
        let items = [parent, done, plan, twin, S.task("wrongTag", planned: monday, project: S.main),
                     S.task("noMatch", .done, completed: friday, project: S.main, tags: [S.tag])]
        let parents = ["done": S.parent, "plan": S.parent, "wrongTag": S.parent]
        let catalog = S.catalog(items, parents: parents)
        let filter = OmniTodayIndex.Filter(query: S.query, project: .project(S.main.id), tag: .tag(S.tag.id))
        let day = try report(items, catalog: catalog, filter: filter)
        #expect(day.completed == [done] && day.upcoming == [plan])
        #expect(day.filter == filter)
        #expect(day.scope.contains(S.main.fullName) && day.scope.contains(S.tag.fullName))
        #expect(day.scope.contains("关键词筛选"))
        #expect(!day.scope.contains(S.query) && !day.scope.contains(S.main.id) && !day.scope.contains(S.tag.id))
    }

    @Test func inboxAndUntaggedRemainDistinctFromAllAndStaleFiltersFailClosed() throws {
        let done = S.task("done", .done, completed: friday)
        let plan = S.task("plan", planned: monday)
        let items = [done, plan, S.task("tagged", .done, completed: friday, tags: [S.tag]),
                     S.task("project", planned: monday, project: S.main)]
        let day = try report(items, filter: .init(query: "  ", project: .inbox, tag: .untagged))
        #expect(day.completed == [done] && day.upcoming == [plan])
        #expect(day.scope == [OmniSyncUI.inbox, PlanGroup.tag.unassigned].joined(separator: PlanReport.Format.separator))
        let empty = try report(items, filter: .init(project: .project(S.other.id)))
        #expect(empty.completed.isEmpty && empty.upcoming.isEmpty)
        #expect(throws: Problem.self) { try report(items, filter: .init(project: .project(S.absent))) }
        #expect(throws: Problem.self) { try report(items, filter: .init(tag: .tag(S.absent))) }
    }

    @Test func repeatHistoryCountsEachOccurrenceAndKeepsCurrentPlan() throws {
        let series = S.task(S.series, planned: monday)
        var first = S.task(S.first, .done, completed: friday)
        var second = S.task(S.secondID, .done, completed: friday)
        first.title = series.title
        second.title = series.title
        first.reviewID = series.id
        let items = [series, first, second]
        var catalog = S.catalog(items)
        let past = OmniCatalog.CompletionState(repeating: false, past: true, modified: nil)
        catalog.completionStates = [S.series: .init(repeating: true, past: false, modified: nil),
                                    S.first: past, S.secondID: past]
        let day = try report(items, catalog: catalog)
        #expect(day.completed == [first, second] && day.upcoming == [series])
    }

    @Test func folderBacklogUsesCurrentStatesAndTheSelectedDayWithStrictDeadlines() throws {
        let now = friday.addingTimeInterval(S.second)
        let parent = S.task(S.parent, planned: friday, project: S.main)
        let child = S.task("child", project: S.main)
        let due = S.task("due", planned: friday, due: now, project: S.main)
        let overdue = S.task("overdue", .doing, planned: monday, due: friday, project: S.twin)
        let later = S.task("later", planned: monday, project: S.main)
        let done = S.task("completed", .done, completed: now, due: friday, project: S.main)
        let items = [parent, child, due, overdue, done, later, S.task("following", project: S.main),
                     S.task("missing", planned: friday, project: S.main, missing: true),
                     S.task("dropped", .cancelled, planned: friday, project: S.main),
                     S.task("next", due: saturday, project: S.main),
                     S.task("recent", .done, completed: monday, due: friday, project: S.main),
                     S.task("inbox", planned: friday), S.task("inboxPlan", planned: monday)]
        let catalog = S.catalog(items, parents: ["child": S.parent, "following": "later"])
        let filter = OmniTodayIndex.Filter(folderID: S.folder.id)
        let today = try report(items, catalog: catalog, filter: filter, now: now)
        #expect(today.completed == [done] && today.overdue == [overdue])
        #expect(today.pending == [due, parent, child])
        #expect(today.upcoming == [overdue, later])
        #expect(today.overlappingUpcoming == [overdue.id])
        let history = try report(items, catalog: catalog, filter: filter, now: monday)
        #expect(history.completed == [done] && history.overdue == [overdue, due])
        #expect(history.pending == [parent, child] && history.upcoming == today.upcoming)
        let legacy = try report(items, catalog: catalog, now: now)
        #expect(legacy.pending.isEmpty && legacy.overdue.isEmpty && legacy.overlappingUpcoming.isEmpty)
        #expect(legacy.upcoming.map(\.title) == [overdue.title, later.title, "inboxPlan"])
    }

    @Test func folderReportRejectsMissingScopeAndProjectThatMovedOutsideIt() throws {
        let empty = OmniCatalog.Folder(id: "empty", name: S.folder.name, parentID: nil)
        let item = S.task("done", .done, completed: friday, project: S.main)
        let catalog = OmniCatalog(folders: [empty, S.folder], projects: [S.project], taskIDs: [item.title], parents: [:])
        let day = try report([item], catalog: catalog, filter: .init(folderID: empty.id))
        #expect(day.completed.isEmpty && day.scope.contains(empty.name))
        #expect(!day.scope.contains(empty.id) && !day.scope.contains(S.folder.id))
        let filters: [OmniTodayIndex.Filter] = [.init(folderID: S.absent), .init(project: .inbox, folderID: S.folder.id),
                                                .init(project: .project(S.main.id), folderID: empty.id)]
        for filter in filters {
            #expect(throws: Problem.self) { try report([item], catalog: catalog, filter: filter) }
        }
    }

    @Test func historyVisitsCivilDaysAndRejectsUnsafeDatesAndOffsets() throws {
        let previous = WeekPolicy.prior, next = WeekPolicy.next
        let leap = try #require(WorkDay.previousOrNext(friday, by: previous, now: friday))
        #expect(WeekPolicy.key(leap) == "2024-02-29")
        #expect(WorkDay.previousOrNext(friday.addingTimeInterval(S.second), by: next, now: monday) == saturday)
        #expect(WorkDay.previousOrNext(monday, by: previous, now: monday) == sunday)
        #expect(WorkDay.previousOrNext(monday, by: next, now: monday) == nil)
        #expect(WorkDay.previousOrNext(PlanPolicy.earliest, by: previous) == nil)
        for offset in [Int.min, .zero, Int.max] {
            #expect(WorkDay.previousOrNext(friday, by: offset, now: monday) == nil)
        }
        for date in [S.invalidDate, .distantPast, .distantFuture, saturday] {
            #expect(WorkDay.previousOrNext(date, by: previous, now: friday) == nil)
            #expect(throws: Problem.self) { try report([], date: date) }
        }
        #expect(throws: Problem.self) { try report([], now: S.invalidDate) }
        #expect(throws: Problem.self) { try report([], date: PlanPolicy.latest, now: PlanPolicy.latest) }
    }

    @Test func rejectsMalformedInputOrCancelledWork() async throws {
        let item = S.task("done", .done, completed: friday)
        let long = String(repeating: "词", count: PlannerLayout.filterLimit + 1)
        #expect(throws: Problem.self) { try report([item], filter: .init(query: long)) }
        #expect(throws: Problem.self) { try report([item], filter: .init(query: "a\nb")) }
        #expect(throws: Problem.self) { try report([item], filter: .init(project: .project(""))) }
        #expect(throws: Problem.self) { try report([item], catalog: S.catalog([])) }
        #expect(throws: Problem.self) { try report([item, item]) }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try self.report([item])
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func maximumCatalogPreservesOrderWithoutTruncationAndRejectsOverflow() throws {
        let items = (0..<PlanPolicy.maxRemote).map { index in
            index.isMultiple(of: 2) ? S.task("item\(index)", .done, completed: friday)
                                    : S.task("item\(index)", planned: monday)
        }
        let day = try report(items.reversed(), catalog: S.catalog(items))
        #expect(day.completed.map(\.id) == items.filter { $0.status == .done }.map(\.id))
        #expect(day.upcoming.map(\.id) == items.filter { $0.status == .todo }.map(\.id))
        #expect(throws: Problem.self) { try report(items + [S.task("extra")]) }
    }
}
