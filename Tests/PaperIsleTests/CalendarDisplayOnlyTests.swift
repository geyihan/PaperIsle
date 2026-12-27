import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("仅显示日历的展示和工时")
struct CalendarDisplayOnlyTests {
    private let day: Date
    private let request: MeetingRequest
    private let interval: DateInterval
    private let duration = PlanClock.minutesPerHour
    private let settings = PlanCapacitySettings()

    init() throws {
        day = try WeekPolicy.decode("2026-12-28")
        request = try MeetingRequest(on: day, selection: MeetingFixture.sources, revision: nil)
        interval = try MeetingSchedule.interval(day: day, clock: settings.workdayStart, minutes: duration)
    }

    private var reference: CalendarBusySpan {
        .init(start: interval.start, end: interval.end, isAllDay: false, displayOnly: true)
    }

    private var allDay: CalendarBusySpan {
        .init(start: request.day.start, end: request.day.end, isAllDay: true, displayOnly: true)
    }

    private var task: PlanItem {
        PlanItem(title: "排期任务", planned: day, plannedClock: settings.workdayStart, estimatedMinutes: duration)
    }

    @Test("日周网格保留匿名时间块和全天标记，同一时段的任务不触发冲突")
    func referenceOnGrids() throws {
        var named = reference
        let title = "合成日程"
        named.title = title
        let spans = [reference, named, allDay]
        let timeline = DayTimelineLayout.build(date: day, items: [task], catalog: nil, busy: spans)
        let block = try #require(timeline.timedBlocks.first)
        #expect(block.overlappingMeetings.isEmpty)
        #expect(timeline.allDayMeetings == [allDay])
        #expect(timeline.meetingBlocks.allSatisfy { $0.displayOnly })
        let grid = try #require(WeekGridCalendar(date: day, snapshot: timeline, enabled: true))
        #expect(grid.allDayCount == 1)
        #expect(grid.slots.count == timeline.meetingBlocks.count)
        #expect(grid.slots.count == 2)
        for slot in grid.slots {
            #expect(grid.label(slot).contains(TimelineCalendarLabel.displayOnly))
            #expect(!grid.label(slot).contains(title))
        }
        #expect(MeetingSchedule.notice(for: interval, feed: .init(status: .ready, spans: spans)) == nil)
        #expect(MeetingSchedule.notice(for: interval, feed: .init(status: .partial, spans: spans)) == MeetingSchedule.unknown)
    }

    @Test("日周报告排除仅显示的全天和定时日程，正常日历重叠仍只扣一次")
    func summariesAndCapacity() throws {
        var busy = reference, counted = allDay
        busy.displayOnly = false
        counted.displayOnly = false
        for includeBusy in [false, true] {
            let spans = [reference, allDay] + (includeBusy ? [busy, busy, counted] : [])
            let feed = CalendarBusyFeed.Result(status: .ready, spans: spans)
            let minutes = includeBusy ? duration : .zero
            let notice = MeetingSchedule.notice(for: interval, feed: feed)
            #expect(notice == (includeBusy ? MeetingSchedule.warning : nil))
            for weekly in [false, true] {
                let summary = try MeetingSummary(request: request, weekly: weekly, feed: feed)
                #expect(summary.minutes == minutes)
                #expect(summary.allDay == (includeBusy ? 1 : 0))
            }
            let days = DayCapacityEngine.summarize(days: [day], items: [task], catalog: nil, settings: settings, busy: spans)
            let load = try #require(days[day])
            #expect(load.scheduledMinutes == duration)
            #expect(load.meetingMinutes == minutes)
            #expect(load.availableMinutes == settings.dailyWorkMinutes - minutes)
        }
    }

    @Test("按小时和按项数寻找空档均跳过仅显示日历，仍验证输入时间")
    func slotSearch() throws {
        let candidate = PlanItem(title: "未排期任务", estimatedMinutes: duration)
        var busy = reference
        busy.displayOnly = false
        for mode in PlanCapacitySettings.Mode.allCases {
            var preferences = settings
            preferences.mode = mode
            func firstSlot(_ spans: [CalendarBusySpan]) throws -> DateInterval? {
                let plan = try GanttSlotPlan(range: request.day, now: day, settings: preferences,
                                             feed: .init(status: .ready, spans: spans), enabled: true,
                                             readable: true, scheduled: [], catalog: nil)
                return try plan.slots(for: candidate).first
            }
            #expect(try firstSlot([reference, allDay]) == interval)
            #expect(try firstSlot([reference, busy])?.start == interval.end)
            let invalid = CalendarBusySpan(start: day, end: day, isAllDay: false, displayOnly: true)
            #expect(throws: Problem.self) { try firstSlot([invalid]) }
        }
    }
}
