import Foundation

/// All figures describe a single execution over its lifetime. Period totals
/// still come from TaskBoardPeriod and never feed back into this calculation.
struct PlanNextStep: Equatable, Sendable {
    enum Action: Equatable, Sendable { case append, schedule }
    private enum Rule {
        static let full = 1.0
        static let midnightOffset = 1
    }

    let actualSeconds: Int
    let estimateMinutes: Int?
    let remainingMinutes: Int?
    let gapMinutes: Int?
    let nextStart: Date?
    let nextHasTime: Bool
    let active: Bool
    let idleDays: Int?
    let unscheduled: Bool
    let needsScheduleReview: Bool
    let action: Action?

    var progress: Double? {
        guard let estimateMinutes else { return nil }
        let seconds = estimateMinutes * PlanWorkPolicy.secondsPerMinute
        return min(Rule.full, Double(actualSeconds) / Double(seconds))
    }

    init?(item: PlanItem, now: Date, calendar: Calendar = PlanPolicy.calendar,
          catalog: OmniCatalog? = nil, settings: PlanCapacitySettings = .init(),
          schedule: OmniPlanSchedule? = nil) {
        guard item.isUnfinished, (try? settings.validate()) != nil else { return nil }
        var evaluated = item
        evaluated.estimatedMinutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
        guard let effort = try? PlanRemainder(item: evaluated, now: now, calendar: calendar) else { return nil }
        actualSeconds = effort.actualSeconds
        estimateMinutes = evaluated.estimatedMinutes
        remainingMinutes = effort.remainingMinutes
        idleDays = Self.inactiveDays(item.workLog, now: now, calendar: calendar)
        unscheduled = item.planned == nil && schedule == nil

        if let parts = item.scheduleParts {
            // The original day and clock mirror the first part. Only future
            // parts reduce the gap, including pinned reservations.
            guard parts.allSatisfy({ $0.uses(calendar.timeZone) }) else { return nil }
            nextStart = parts.lazy.compactMap { try? $0.interval(calendar: calendar).start }
                .first(where: { $0 > now })
            nextHasTime = nextStart != nil
            active = effort.active
            gapMinutes = effort.gapMinutes
            if let gap = effort.gapMinutes, gap > .zero, let room = item.remainingPartMinutes, gap <= room,
               WeekBacklogModel.canAppend(item, remainder: effort) {
                action = .append
            } else { action = nil }
            // Old reservations still consume the archive's booking budget.
            // An unrecorded past block cannot be silently booked a second time.
            needsScheduleReview = !active && action == nil &&
                (gapMinutes.map { $0 > .zero } ?? (nextStart == nil))
            return
        }

        gapMinutes = nil
        needsScheduleReview = false
        if let schedule {
            guard (try? PlanPolicy.validateDate(schedule.day)) != nil,
                  (try? PlanPolicy.validateDate(schedule.time)) != nil,
                  schedule.time.map({ calendar.isDate($0, inSameDayAs: schedule.day) }) ?? true else { return nil }
        }
        do {
            if let interval = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings, calendar: calendar) {
                var start = interval.start
                if item.plannedClock == nil, item.origin == .omniFocus, let id = item.remoteID,
                   let exact = catalog?.plannedDates?[id], exact >= start, exact < interval.end { start = exact }
                active = start <= now && now < interval.end
                nextStart = start > now ? start : nil
                nextHasTime = nextStart != nil
            } else {
                active = false
                let day = item.planned ?? schedule?.day
                let clock = day == schedule?.day ? schedule?.time : nil
                if let clock { nextStart = clock > now ? clock : nil }
                else { nextStart = day.flatMap { $0 >= calendar.startOfDay(for: now) ? $0 : nil } }
                nextHasTime = nextStart != nil && clock != nil
            }
        } catch { return nil }
        let ordinary = (item.durationDays ?? PlanCapacitySettings.durationDaysRange.lowerBound)
            == PlanCapacitySettings.durationDaysRange.lowerBound
        action = ordinary && !active && nextStart == nil && schedule?.inherited != true &&
            item.schedulePinned != true && effort.remainingMinutes != .zero &&
            !GanttScheduleSpan.isMilestone(item, settings: settings) ? .schedule : nil
    }

    private static func inactiveDays(_ log: PlanWorkLog?, now: Date, calendar: Calendar) -> Int? {
        // Sessions can arrive out of order. An interval ending at midnight
        // contributes to the previous day only. Legacy totals have no date.
        guard let log else { return nil }
        var latest: Date?
        for session in log.sessions {
            for span in session.spans where span.start < now {
                let end = min(span.end, now)
                latest = max(latest ?? end, end)
            }
        }
        guard let latest else { return nil }
        let lastDay = calendar.startOfDay(for: latest)
        let days = calendar.dateComponents([.day], from: lastDay, to: calendar.startOfDay(for: now)).day
        guard let days else { return nil }
        let elapsed = days + (lastDay == latest ? Rule.midnightOffset : .zero)
        return elapsed >= PlanPolicy.weekDays ? elapsed : nil
    }
}
