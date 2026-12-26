import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("每日可用小时与双口径负荷计算引擎")
struct DayCapacityEngineTests {
    private let calendar = PlanPolicy.calendar
    private let today: Date
    private let tomorrow: Date

    init() throws {
        let monday = try WeekPolicy.decode("2026-12-28")
        today = monday
        tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: monday))
    }

    private func time(_ day: Date, hour: Int, minute: Int = 0) throws -> Date {
        try #require(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day))
    }

    @Test("会议扣除跨日截断、重叠并集去重、相邻不冲突且全天日程不扣减可用小时")
    func meetingIntervalMath() throws {
        let spans: [CalendarBusySpan] = [
            // Cross-midnight meeting starting yesterday 22:00 to today 02:00 -> 120m today.
            CalendarBusySpan(start: try time(today, hour: 0).addingTimeInterval(-7200),
                             end: try time(today, hour: 2), isAllDay: false),
            // Overlapping pair: 09:00-10:30 and 10:00-11:00 -> union is 120m, not 150m.
            CalendarBusySpan(start: try time(today, hour: 9), end: try time(today, hour: 10, minute: 30), isAllDay: false),
            CalendarBusySpan(start: try time(today, hour: 10), end: try time(today, hour: 11), isAllDay: false),
            // Adjacent block: 11:00-12:00 -> 60m, no conflict with 10:00-11:00.
            CalendarBusySpan(start: try time(today, hour: 11), end: try time(today, hour: 12), isAllDay: false),
            // All-day event -> excluded from hourly deduction.
            CalendarBusySpan(start: today, end: tomorrow, isAllDay: true)
        ]

        let minutes = CalendarBusyEngine.meetingMinutes(on: today, spans: spans, calendar: calendar)
        #expect(minutes == 300) // 120 + 120 + 60
        let a = DateInterval(start: try time(today, hour: 10), end: try time(today, hour: 11))
        let b = DateInterval(start: try time(today, hour: 11), end: try time(today, hour: 12))
        #expect(!CalendarBusyEngine.overlaps(a, b))
        let c = DateInterval(start: try time(today, hour: 10, minute: 30), end: try time(today, hour: 11, minute: 30))
        #expect(CalendarBusyEngine.overlaps(a, c))
    }

    @Test("未估时任务不混算小时，会议扣减至 0 可用小时时排入任务仍判超限")
    func unestimatedIsolationAndZeroCapacity() throws {
        var settings = PlanCapacitySettings()
        settings.mode = .hours
        settings.dailyWorkMinutes = 360 // 6h

        let est1 = PlanItem(title: "需求设计", planned: today, estimatedMinutes: 120)
        let est2 = PlanItem(title: "联调", planned: today, estimatedMinutes: 150)
        let unest = PlanItem(title: "临时确认", planned: today)
        let done = PlanItem(title: "已完成", status: .done, planned: today, completed: today, estimatedMinutes: 180)
        let cancelled = PlanItem(title: "已取消", status: .cancelled, planned: today, estimatedMinutes: 180)

        let meeting = CalendarBusySpan(start: try time(today, hour: 14), end: try time(today, hour: 15, minute: 30), isAllDay: false)
        let map = DayCapacityEngine.summarize(
            days: [today],
            items: [est1, est2, unest, done, cancelled],
            catalog: nil,
            settings: settings,
            busy: [meeting],
            calendar: calendar
        )
        let summary = try #require(map[today])
        #expect(summary.meetingMinutes == 90)
        #expect(summary.availableMinutes == 270) // 360 - 90
        #expect(summary.scheduledMinutes == 270) // 120 + 150 (unest not guessed!)
        #expect(summary.unestimatedCount == 1)
        #expect(summary.scheduledCount == 3)
        #expect(!summary.isOverloaded)
        #expect(summary.compactLabel == "4.5h+1/4.5h")

        // When meetings eat the entire day (0 available), even 1 unestimated task overloads the day.
        let fullDayMeeting = CalendarBusySpan(start: try time(today, hour: 9), end: try time(today, hour: 16), isAllDay: false)
        let zeroMap = DayCapacityEngine.summarize(
            days: [today], items: [unest], catalog: nil, settings: settings, busy: [fullDayMeeting], calendar: calendar
        )
        let zeroSummary = try #require(zeroMap[today])
        #expect(zeroSummary.availableMinutes == 0 && zeroSummary.isOverloaded)
    }

    @Test("推迟、阻塞、暂停项目默认排除出负荷，父子同时排期时不重复计数，WorkloadAnalysis 小时模式一致")
    func availabilityExclusionAndParentLeafRollup() throws {
        let onHoldProject = OmniCatalog.Project(id: "p_hold", name: "暂停项目", folderID: nil, status: .onHold)
        let activeProject = OmniCatalog.Project(id: "p_act", name: "进行项目", folderID: nil, status: .active)
        let holdFacet = PlanFacet(id: "p_hold", path: ["暂停项目"])
        let actFacet = PlanFacet(id: "p_act", path: ["进行项目"])

        let available = PlanItem(title: "可用", origin: .omniFocus, planned: today, project: actFacet,
                                 remoteID: "t_avail", remotePlan: today)
        let deferred = PlanItem(title: "推迟", origin: .omniFocus, planned: today, project: actFacet,
                                remoteID: "t_defer", remotePlan: today)
        let blocked = PlanItem(title: "阻塞", origin: .omniFocus, planned: today, project: actFacet,
                               remoteID: "t_block", remotePlan: today)
        let held = PlanItem(title: "暂停", origin: .omniFocus, planned: today, project: holdFacet,
                            remoteID: "t_hold", remotePlan: today)

        // Local parent + independently scheduled child -> only child counts.
        let localParent = PlanItem(title: "父任务", planned: today, estimatedMinutes: 180)
        var localChild = PlanItem(title: "子任务", planned: today, estimatedMinutes: 60)
        localChild.localParentID = localParent.id

        // Explicit local dependency blocks successor.
        let depSucc = PlanItem(title: "被前置阻塞", planned: today, estimatedMinutes: 120)
        let dep = PlanDependency(predecessorID: localChild.id, successorID: depSucc.id)

        let catalog = OmniCatalog(
            folders: [],
            projects: [onHoldProject, activeProject],
            taskIDs: ["t_avail", "t_defer", "t_block", "t_hold"],
            parents: [:],
            tags: [],
            plannedDates: ["t_avail": today, "t_defer": today, "t_block": today, "t_hold": today],
            displayOnly: [],
            completionStates: Dictionary(uniqueKeysWithValues: ["t_avail", "t_defer", "t_block", "t_hold"].map {
                ($0, OmniCatalog.CompletionState(repeating: false, past: false, modified: nil))
            }),
            taskMeta: [
                "t_avail": .init(estimatedMinutes: 120, availability: .available),
                "t_defer": .init(estimatedMinutes: 120, deferDate: tomorrow, availability: .available),
                "t_block": .init(estimatedMinutes: 120, availability: .blocked),
                "t_hold": .init(estimatedMinutes: 120, availability: .available)
            ]
        )

        let all = [available, deferred, blocked, held, localParent, localChild, depSucc]
        var settings = PlanCapacitySettings()
        settings.mode = .hours
        settings.dailyWorkMinutes = 150 // 2.5h -> 120 + 60 = 180m > 150m -> overload!

        let excluded = try #require(DayCapacityEngine.summarize(
            days: [today], items: all, catalog: catalog, dependencies: [dep], settings: settings, calendar: calendar
        )[today])
        // Only `available` (120m) + `localChild` (60m) count = 180m, 2 items.
        #expect(excluded.scheduledMinutes == 180)
        #expect(excluded.scheduledCount == 2)
        #expect(excluded.isOverloaded)

        // Including unavailable adds deferred(120) + blocked(120) + held(120) + depSucc(120) = 660m.
        settings.includeUnavailableInWorkload = true
        let included = try #require(DayCapacityEngine.summarize(
            days: [today], items: all, catalog: catalog, dependencies: [dep], settings: settings, calendar: calendar
        )[today])
        #expect(included.scheduledMinutes == 660)
        #expect(included.scheduledCount == 6)

        // WorkloadAnalysis hours mode uses identical engine output.
        settings.includeUnavailableInWorkload = false
        let scope = try WorkloadScope(items: all, catalog: catalog, preferences: .init(), filter: .init(),
                                      dependencies: [dep])
        let analysis = try WorkloadAnalysis(scope: scope, now: try time(today, hour: 9), settings: settings)
        let dayRow = try #require(analysis.days.first)
        #expect(analysis.mode == .hours)
        #expect(dayRow.plannedMinutes == 180 && dayRow.availableMinutes == 150)
        #expect(analysis.counts[.overload] == all.count)
    }
}
