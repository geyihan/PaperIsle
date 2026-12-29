import Foundation
import IsleCore

/// Construct a single, fully scheduled local task. No placeholder is persisted before
/// calendar capacity, the local creation form and the user's work scope all agree.
struct TodayQuickTask: Sendable {
    enum Rule {
        static let title = "任务名称"
        static let missing = Problem("请填写任务名称。")
        static let duration = Problem("时长须为正整数分钟，且不能超出所选空档。")
        static let stale = Problem("时段或可用容量已变化，请重新选择空档。")
        static let milestone = Problem("里程碑不占用时间，请选择其他标签。")
    }
    let title: String
    let minutes: Int
    let interval: DateInterval
    let scope: TodaySlotPlan.Scope

    init(title: String, amount: String, opening: DateInterval, scope: TodaySlotPlan.Scope, now: Date) throws {
        try PlanPolicy.checkInput(title, Rule.title, limit: PlanPolicy.maxTitle)
        guard !title.clean.isEmpty else { throw Rule.missing }
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(opening.start)
        try PlanPolicy.validateDate(opening.end)
        try scope.filter.validateSources()
        guard scope.zone == .current, scope.filter.folderID == nil, opening.start >= now,
              let day = PlanPolicy.calendar.dateInterval(of: .day, for: now), opening.end <= day.end,
              let clock = PlanClock(date: opening.start), clock.exactDate(on: now) == opening.start
        else { throw Rule.stale }
        guard amount.utf8.count <= String(PlanClock.minutesPerDay).count,
              amount.allSatisfy({ $0.isASCII && $0.isNumber }), let minutes = Int(amount),
              PlanSchedulePart.minutesRange.contains(minutes) else { throw Rule.duration }
        let part = PlanSchedulePart(day: day.start, clock: clock, minutes: minutes)
        let interval = try part.interval()
        guard interval.end <= opening.end else { throw Rule.duration }
        self.interval = interval
        self.minutes = minutes
        self.title = title.clean
        self.scope = scope
    }

    func prepare(_ snapshot: TodaySlotPlan.Snapshot, now: Date) throws -> PlanItem {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard scope.zone == .current, interval.start >= now, let clock = PlanClock(date: interval.start),
              clock.exactDate(on: now) == interval.start else { throw Rule.stale }
        let available = try TodayAvailability(items: snapshot.items, catalog: snapshot.catalog, enabled: scope.enabled,
            preferences: snapshot.preferences, dependencies: snapshot.dependencies, version: scope.version, now: now,
            feed: snapshot.feed, includeCalendar: snapshot.includeCalendar, readable: snapshot.readable)
        guard try available.openings(at: now).contains(where: { $0.start <= interval.start && interval.end <= $0.end })
        else { throw Rule.stale }
        let input = scope.filter.localRequest(version: scope.version, at: interval.start)
        var form = try input.resolve(items: snapshot.items, preferences: snapshot.preferences, catalog: snapshot.catalog,
                                     enabled: scope.enabled, pending: scope.pending, now: now).local
        form.item.title = title
        form.item.plannedClock = clock
        form.item.estimatedMinutes = minutes
        guard !GanttScheduleSpan.isMilestone(form.item, settings: snapshot.preferences.effectiveCapacity)
        else { throw Rule.milestone }
        // An ordinary clock block takes at least the minimum grid duration.
        // A single explicit segment preserves a shorter reservation exactly.
        if minutes < DayTimelineLayout.minBlockMinutes {
            try form.item.setScheduleParts([.init(day: available.range.start, clock: clock, minutes: minutes)])
        }
        let item = try form.checked(now: now)
        let directory = scope.enabled ? snapshot.catalog : nil
        let work = try snapshot.preferences.workScope.resolve(catalog: directory)
        guard item.origin == .local, !work.unavailable, work.includes(item) else { throw PlanWorkScope.outside }
        guard available.newTaskMinutes >= minutes else { throw Rule.stale }
        try snapshot.preferences.checkEditedTags(item.tags, replacing: [], catalog: directory)
        return item
    }
}
