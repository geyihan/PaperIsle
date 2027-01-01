import Foundation
import IsleCore
import OSLog

/// A menu opening observes one planner revision. Never start a sync, request
/// calendar permission or carry task notes and event content back to the menu.
struct CaptureDaySummary: Sendable {
    let capacity: String
    let next: String
    let focus: String

    private enum Copy {
        static let empty = "今天没有后续定时任务"
        static let idle = "未开启专注", running = "专注中", paused = "已暂停"
        static let countdown = "倒计时", ended = "本轮结束", sleeping = "休眠待核对"
        static let separator = " · ", space = " ", ratio = " / "
        static let remaining = "余 ", excess = "超出 ", count = " 项", missing = " 项未估时"
        static let noCalendar = "日历未计入", partialCalendar = "仅计部分日历"
        static let deducted = "已扣日历 ", review = Problem("分段排期时区已变化，请在计划中心核对。")
    }

    @MainActor static func focusLabel(_ model: Workspace, now _: Date = .now) -> String {
        // FocusSessionState already accounts for sleep, pausing and countdown
        // rounds with its monotonic clock. Reading it must not advance the timer.
        guard let session = model.focusSession else { return Copy.idle }
        let clock = FocusTimerMath.formatClock(session.displayedSeconds)
        let state: String
        if session.sleepSeconds > .zero { state = Copy.sleeping }
        else if session.countdownFinished { state = Copy.ended }
        else if !session.running { state = Copy.paused }
        else if case .countdown = session.mode { state = Copy.countdown }
        else { state = Copy.running }
        return state + Copy.space + clock
    }

    @MainActor static func load(_ model: Workspace, now: Date = .now) async throws -> Self {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard model.calendarWorkspaceReady else { throw PlanArchivePolicy.unavailable }
        let store = model.plans
        guard store.issue == nil else { throw PlanArchivePolicy.unavailable }
        let started = Date.now, zone = TimeZone.current, version = store.generation
        let check = store.reviewRevisionCheck()
        let items = store.items, dependencies = store.dependencies, preferences = store.preferences
        let enabled = model.omniEnabled
        let permit = enabled ? model.omniRefresh.permit : nil
        let catalog = enabled ? store.catalog : nil
        let usesHours = preferences.effectiveCapacity.mode == .hours
        let calendar = usesHours && CalendarBusyFeed.enabled ? PlannerVisibleCapacity.CalendarAccess.current : nil
        guard !enabled || !model.omniRefresh.requiresRefresh else { throw OmniWritePolicy.refresh }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try permit?.checkSettings()
            let result = try read(items: items, preferences: preferences, catalog: catalog,
                                  dependencies: dependencies, now: now, calendarEnabled: calendar != nil,
                                  access: { .current }, query: CalendarBusyFeed.query)
            try check()
            try permit?.checkSettings()
            return result
        }
        let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                          onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard store.issue == nil, store.generation == version, model.calendarWorkspaceReady,
              model.omniEnabled == enabled, permit?.current != false,
              !enabled || !model.omniRefresh.requiresRefresh, zone == .current,
              PlanPolicy.calendar.isDateInToday(started),
              !usesHours || CalendarBusyFeed.enabled == (calendar != nil),
              calendar == nil || calendar == PlannerVisibleCapacity.CalendarAccess.current else {
            PlanArchivePolicy.log.debug("Discarded a stale menu day summary")
            throw PlanArchivePolicy.stale
        }
        return Self(capacity: value.capacity, next: value.next, focus: focusLabel(model, now: now))
    }

    struct Reading: Sendable {
        let capacity: String
        let next: String
    }

    static func read(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                     dependencies: [PlanDependency], now: Date, calendarEnabled: Bool,
                     access: () -> PlannerVisibleCapacity.CalendarAccess,
                     query: (DateInterval) -> CalendarBusyFeed.Result) throws -> Reading {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        let calendar = PlanPolicy.calendar
        guard items.count <= PlanPolicy.maxItems, let day = calendar.dateInterval(of: .day, for: now)
        else { throw PlanPolicy.invalid }
        try preferences.validate()
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let completion = OmniCompletionAccess(enabled: catalog != nil, catalog: catalog)
        let closed = Set((catalog?.projects ?? []).compactMap {
            $0.status == .done || $0.status == .dropped ? $0.id : nil
        })
        let visible = try items.filter { item in
            try Task.checkCancellation()
            guard item.isUnfinished, work.includes(item) else { return false }
            guard item.origin == .omniFocus else { return true }
            guard let catalog, let id = item.remoteID, !completion.isHistorical(id),
                  item.project.map({ !closed.contains($0.id) }) != false,
                  catalog.taskMeta?[id]?.availability != .dropped else { return false }
            return true
        }
        let settings = preferences.effectiveCapacity
        let useCalendar = calendarEnabled && settings.mode == .hours
        let load: PlannerVisibleCapacity
        do {
            guard let result = try PlannerVisibleCapacity.load(interval: day, visible: visible,
                allItems: items, catalog: catalog, dependencies: dependencies, settings: settings,
                calendarEnabled: useCalendar, access: access, query: query) else { throw PlanPolicy.invalid }
            load = result
        } catch PlannerVisibleCapacity.Issue.changedZone { throw Copy.review }

        // A summary of the day uses the full daily budget, not minutes left
        // before midnight. Only explicit starts compete for the next slot.
        var first: Date?
        var next = Copy.empty
        let index = PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies)
        for item in visible {
            try Task.checkCancellation()
            guard let planned = item.planned, planned < day.end,
                  item.scheduleParts != nil || planned >= day.start,
                  let step = PlanNextStep(item: item, now: now, calendar: calendar,
                                          catalog: catalog, settings: settings),
                  step.nextHasTime, let date = step.nextStart, date > now, date < (first ?? day.end),
                  let clock = PlanClock(date: date, in: calendar.timeZone) else { continue }
            let availability = PlanTimeModel.availability(for: item, referenceDay: day.start, catalog: catalog,
                projectStatuses: index.statuses, blockedByDependency: index.blocked, calendar: calendar)
            guard availability.isAvailable else { continue }
            first = date
            next = clock.label + Copy.space + item.title
        }
        guard let daily = load.days.first else { throw PlanPolicy.invalid }
        return Reading(capacity: capacityLabel(daily, calendarEnabled: useCalendar, warning: load.warning),
                       next: next)
    }

    private static func capacityLabel(_ day: DayCapacitySummary, calendarEnabled: Bool, warning: String?) -> String {
        let counts = day.mode == .count
        let budget = counts ? day.dailyCountLimit : day.availableMinutes
        let used = counts ? day.scheduledCount : day.scheduledMinutes
        func amount(_ value: Int) -> String {
            counts ? String(value) + Copy.count : PlanTimeModel.formatMinutes(value)
        }
        var parts = [(used > budget ? Copy.excess : Copy.remaining) +
                     amount(abs(budget - used)) + Copy.ratio + amount(budget)]
        if !counts {
            if day.unestimatedCount > .zero { parts.append(String(day.unestimatedCount) + Copy.missing) }
            if calendarEnabled, warning == CalendarBusyFeed.Status.partial.warning {
                parts.append(Copy.partialCalendar)
            } else if !calendarEnabled || warning != nil {
                parts.append(Copy.noCalendar)
            } else if day.meetingMinutes > .zero {
                parts.append(Copy.deducted + amount(day.meetingMinutes))
            }
        }
        return parts.joined(separator: Copy.separator)
    }
}
