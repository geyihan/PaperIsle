import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("关闭 OmniFocus 后本机保留时段的占用")
struct InactiveCalendarOccupancyTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let localTitle = "阅读练习", remoteTitle = "本机保留的安排"
        static let remoteID = "sampleRemote", calendar = "sampleCalendar", event = "sampleEvent"
        static let clock = PlanCapacitySettings().workdayStart
        static let duration = PlanCapacitySettings.defaultBlock
        static let pair = 2, one = 1
    }

    private typealias S = Sample
    private let day: Date
    private let remote: PlanItem
    private let slot: DateInterval
    private let version = UUID()

    init() throws {
        let monday = try WeekPolicy.decode(S.monday)
        day = monday
        remote = PlanItem(title: S.remoteTitle, origin: .omniFocus, planned: monday, original: monday,
                          project: ActionFixture.facet, remoteID: S.remoteID, remotePlan: monday,
                          plannedClock: S.clock)
        slot = try MeetingSchedule.interval(day: monday, clock: S.clock, minutes: S.duration)
    }

    // Exercise the mirror exclusion without modifying the app's shared index or querying EventKit.
    private func mirroredFeed() throws -> CalendarBusyFeed.Result {
        let draft = CalendarEventDraft(token: UUID(), calendarID: S.calendar, interval: slot, title: S.remoteTitle)
        var link = CalendarSyncLink(item: remote, draft: draft)
        try link.adopt(.init(token: draft.token, eventID: S.event, calendarID: S.calendar,
                             interval: slot, titleHash: draft.titleHash))
        var coverage = CalendarMirrorCoverage()
        let covered = coverage.scheduled([remote], catalog: nil, generation: version, omniEnabled: false)
        let links = [link.occurrence: link].filter { covered.contains($0.key) }
        let hidden = CalendarMirrorIndex(links: links).contains(url: CalendarEventMarker.url(link.token),
            eventID: S.event, calendarID: S.calendar, start: slot.start, end: slot.end)
        try #require(hidden)
        return .init(status: .ready)
    }

    @Test("周概览与时间网格识别同一冲突，已去重的日程不再扣减容量")
    func weekAndGrid() throws {
        let local = PlanItem(title: S.localTitle, planned: day, plannedClock: S.clock, estimatedMinutes: S.duration)
        let request = PlanRequest(version: version, restricted: false, filter: .init(scope: .week, focus: day),
            omniEnabled: false, projectDisplay: .automatic, calendarEnabled: true, calendarRevision: UUID(),
            zone: .current, today: day, timeline: true, backlog: .unscheduled)
        let page = try PlanCalendarSnapshot(request: request, items: [remote, local], preferences: .init(),
            libraries: [:], catalog: nil, dependencies: [], calendar: mirroredFeed(), now: day)
        let budget = try #require(page.projection.dayCapacities[day])
        #expect(budget.meetingMinutes == .zero && budget.scheduledCount == S.pair)
        #expect(budget.unestimatedCount == S.one && budget.scheduledMinutes == S.duration)
        let grid = try #require(page.timeline[day])
        #expect(grid.timedBlocks.filter(\.overlapsVisibleTask).count == S.pair)
        #expect(page.weekConflicts.first[local.id]?.interval == slot)
        #expect(page.weekConflicts.first[remote.id]?.interval == slot)
        #expect(!page.access.canSchedule(remote))
    }

    @Test("单项、批量、分段避开本机钟点，批量只保留一份默认预留")
    func smartReservations() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = GanttLagArchive(home: home)
        let feed = try mirroredFeed()
        let local = PlanItem(title: S.localTitle, estimatedMinutes: S.duration)
        let items = [local, remote]
        let single = try SmartSlotPlan(request: .init(item: local, day: day, version: version), now: day,
            feed: feed, enabled: true, readable: true, items: items, catalog: nil, preferences: .init(),
            dependencies: [], archive: archive)
        #expect(single.slots.first?.start == slot.end)
        let batch = try SmartBatchPlan(request: .init(day: day, version: version, selected: [local.id]), now: day,
            feed: feed, enabled: true, readable: true, items: items, catalog: nil, preferences: .init(),
            dependencies: [], archive: archive)
        #expect(batch.rows.first?.slots.first?.start == slot.end)
        let first = try #require(batch.days.first)
        #expect(first.before.scheduledMinutes == S.duration && first.before.meetingMinutes == .zero)
        #expect(first.after.scheduledMinutes == S.duration * S.pair)
        let part = PlanSchedulePart(day: day, clock: S.clock, minutes: S.duration)
        var split = local
        try split.setScheduleParts([part])
        let move = try SegmentReschedulePlan(original: split, parts: [part], version: version, now: day,
            items: [split, remote], catalog: nil, preferences: .init(), dependencies: [], archive: archive)
        #expect(throws: Problem.self) {
            try move.recheck([part.id: part], calendarEnabled: true) { _ in feed }
        }
        let choices = try move.suggestions(for: part.id, includeWeekends: false, calendarEnabled: true) { _ in feed }
        let next = try #require(choices.first)
        #expect(try next.interval().start == slot.end)
    }

    @Test("只使用现有本机钟点，不恢复外部目录授权或越过工作范围")
    func readOnlyBoundaries() throws {
        let local = PlanItem(title: S.localTitle, estimatedMinutes: S.duration)
        let proposal = DayTimelineTimeProposal(item: local, targetDay: day, targetClock: S.clock,
                                               targetEstimatedMinutes: nil, version: version)
        func warning(_ other: PlanItem, _ preferences: PlanPreferences = .init()) throws -> String? {
            try PlannerTimeConflicts.notice(for: proposal, items: [local, other], preferences: preferences,
                catalog: nil, dependencies: [], omniEnabled: false)
        }
        let message = try #require(try warning(remote))
        #expect(!message.contains(S.remoteTitle))
        var outside = PlanPreferences()
        outside.workScope.excludedProjects = [ActionFixture.facet.id]
        #expect(try warning(remote, outside) == nil)
        var cleared = remote
        cleared.plannedClock = nil
        #expect(try warning(cleared) == nil)
        var completed = remote
        completed.status = .done
        completed.completed = day
        #expect(try warning(completed) == nil)
        let board = try TaskBoardScope(items: [local, remote], catalog: nil, version: version, enabled: false, now: day)
        #expect(board.cards[remote.reviewIdentity] == nil)
    }
}
