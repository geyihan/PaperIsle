import Foundation

struct ProjectPeriodSummary: Sendable {
    private enum Policy {
        static let zero = 0
        static let one = 1
        static let minProjectionDays = 2
        static let minProjectionSamples = 2
    }

    let timeFraction: Double
    let taskFraction: Double
    let total: Int
    let finished: Int
    let remaining: Int
    let weekIndex: Int
    let weekCount: Int
    let weekCompleted: Int
    let weekSeconds: Int
    let periodCompleted: Int
    let periodSeconds: Int
    let documentCount: Int
    let projectedFinish: Date?
    let weekStart: Date
    let weekEnd: Date

    init(
        items: [PlanItem],
        start: Date,
        end: Date,
        now: Date,
        calendar: Calendar = PlanPolicy.calendar
    ) throws {
        try Task.checkCancellation()
        let weekDays = PlanPolicy.weekDays
        guard items.count <= PlanPolicy.maxItems,
              weekDays > Policy.zero,
              ProjectPeriodArchive.maxDays > Policy.zero else {
            throw PlanPolicy.invalid
        }

        try PlanPolicy.validateDate(start)
        try PlanPolicy.validateDate(end)
        try PlanPolicy.validateDate(now)

        let periodStart = calendar.startOfDay(for: start)
        let periodEnd = calendar.startOfDay(for: end)
        let todayStart = calendar.startOfDay(for: now)

        let endOffset = try Self.dayOffset(from: periodStart, to: periodEnd, calendar: calendar)
        guard endOffset >= Policy.zero else { throw PlanPolicy.invalid }
        let totalDays = endOffset + Policy.one
        guard totalDays <= ProjectPeriodArchive.maxDays else { throw PlanPolicy.invalid }

        let visible = try Self.deduplicatedVisibleItems(from: items)
        try Self.validateProjectConsistency(visible)
        for item in visible {
            try Task.checkCancellation()
            if let completed = item.completed {
                try PlanPolicy.validateDate(completed)
            }
        }
        try PlanWorkLog.validate(visible)

        let todayOffset = try Self.dayOffset(from: periodStart, to: todayStart, calendar: calendar)
        let elapsedCompleteDays = min(max(todayOffset, Policy.zero), totalDays)
        timeFraction = Double(elapsedCompleteDays) / Double(totalDays)

        total = visible.count
        finished = visible.reduce(into: Policy.zero) { count, item in
            if item.status == .done { count += Policy.one }
        }
        remaining = total - finished
        taskFraction = total > Policy.zero ? Double(finished) / Double(total) : .zero
        documentCount = Set(visible.compactMap(\.key)).count

        let totalWeeks = (totalDays + weekDays - Policy.one) / weekDays
        weekCount = totalWeeks

        let activeWeekIndex: Int
        if todayStart < periodStart {
            activeWeekIndex = Policy.zero
        } else if todayStart > periodEnd {
            activeWeekIndex = totalWeeks - Policy.one
        } else {
            activeWeekIndex = todayOffset / weekDays
        }
        weekIndex = todayStart < periodStart ? Policy.zero : activeWeekIndex + Policy.one

        let weekStartOffset = activeWeekIndex * weekDays
        let weekEndOffset = min(weekStartOffset + weekDays - Policy.one, totalDays - Policy.one)
        let computedWeekStart = try Self.shiftDay(periodStart, by: weekStartOffset, calendar: calendar)
        let computedWeekEnd = try Self.shiftDay(periodStart, by: weekEndOffset, calendar: calendar)
        try PlanPolicy.validateDate(computedWeekStart)
        try PlanPolicy.validateDate(computedWeekEnd)
        weekStart = computedWeekStart
        weekEnd = computedWeekEnd

        if todayStart < periodStart {
            weekCompleted = Policy.zero
            weekSeconds = Policy.zero
            periodCompleted = Policy.zero
            periodSeconds = Policy.zero
            projectedFinish = nil
            return
        }

        let weekWindowEnd = try Self.shiftDay(computedWeekEnd, by: Policy.one, calendar: calendar)
        let periodWindowEnd = try Self.shiftDay(periodEnd, by: Policy.one, calendar: calendar)

        weekCompleted = Self.completedCount(
            in: visible,
            start: computedWeekStart,
            exclusiveEnd: weekWindowEnd,
            now: now
        )
        let computedPeriodCompleted = Self.completedCount(
            in: visible,
            start: periodStart,
            exclusiveEnd: periodWindowEnd,
            now: now
        )
        periodCompleted = computedPeriodCompleted

        weekSeconds = Self.intervalSeconds(
            in: visible,
            start: computedWeekStart,
            end: min(weekWindowEnd, now)
        )
        periodSeconds = Self.intervalSeconds(
            in: visible,
            start: periodStart,
            end: min(periodWindowEnd, now)
        )

        projectedFinish = Self.estimateFinish(
            todayStart: todayStart,
            periodStart: periodStart,
            periodEnd: periodEnd,
            todayOffset: todayOffset,
            totalDays: totalDays,
            periodCompleted: computedPeriodCompleted,
            remaining: remaining,
            calendar: calendar
        )
    }

    private static func deduplicatedVisibleItems(from items: [PlanItem]) throws -> [PlanItem] {
        var seenIDs = Set<UUID>()
        var visible: [PlanItem] = []
        visible.reserveCapacity(items.count)
        for item in items {
            try Task.checkCancellation()
            guard seenIDs.insert(item.id).inserted else { continue }
            guard item.status != .cancelled, !item.missing else { continue }
            visible.append(item)
        }
        return visible
    }

    private static func validateProjectConsistency(_ items: [PlanItem]) throws {
        var expectedID: String??
        for item in items {
            if let id = item.project?.id,
               id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw PlanPolicy.invalid
            }
            let currentID = item.project?.id
            if let expectedID {
                guard currentID == expectedID else { throw PlanPolicy.invalid }
            } else {
                expectedID = currentID
            }
        }
    }

    private static func dayOffset(from: Date, to: Date, calendar: Calendar) throws -> Int {
        if calendar.component(.era, from: from) == calendar.component(.era, from: to),
           let fromOrdinal = calendar.ordinality(of: .day, in: .era, for: from),
           let toOrdinal = calendar.ordinality(of: .day, in: .era, for: to) {
            return toOrdinal - fromOrdinal
        }
        guard let days = calendar.dateComponents([.day], from: from, to: to).day else {
            throw PlanPolicy.invalid
        }
        return days
    }

    private static func shiftDay(_ date: Date, by days: Int, calendar: Calendar) throws -> Date {
        guard let shifted = calendar.date(byAdding: .day, value: days, to: date) else {
            throw PlanPolicy.invalid
        }
        return calendar.startOfDay(for: shifted)
    }

    private static func completedCount(
        in items: [PlanItem],
        start: Date,
        exclusiveEnd: Date,
        now: Date
    ) -> Int {
        items.reduce(into: Policy.zero) { count, item in
            guard item.status == .done,
                  let completed = item.completed,
                  completed >= start,
                  completed < exclusiveEnd,
                  completed <= now else {
                return
            }
            count += Policy.one
        }
    }

    private static func intervalSeconds(in items: [PlanItem], start: Date, end: Date) -> Int {
        guard start < end else { return Policy.zero }
        let interval = DateInterval(start: start, end: end)
        return items.reduce(into: Policy.zero) { total, item in
            guard let workLog = item.workLog else { return }
            total += workLog.seconds(in: interval)
        }
    }

    private static func estimateFinish(
        todayStart: Date,
        periodStart: Date,
        periodEnd: Date,
        todayOffset: Int,
        totalDays: Int,
        periodCompleted: Int,
        remaining: Int,
        calendar: Calendar
    ) -> Date? {
        guard todayStart >= periodStart, todayStart <= periodEnd, remaining > Policy.zero else {
            return nil
        }
        let consumedDays = min(todayOffset + Policy.one, totalDays)
        guard consumedDays >= Policy.minProjectionDays,
              periodCompleted >= Policy.minProjectionSamples else {
            return nil
        }
        let (numerator, mulOverflow) = remaining.multipliedReportingOverflow(by: consumedDays)
        let (adjusted, addOverflow) = numerator.addingReportingOverflow(periodCompleted - Policy.one)
        guard !mulOverflow, !addOverflow else { return nil }
        let daysNeeded = adjusted / periodCompleted
        guard let rawFinish = calendar.date(byAdding: .day, value: daysNeeded, to: todayStart) else {
            return nil
        }
        let finish = calendar.startOfDay(for: rawFinish)
        do {
            try PlanPolicy.validateDate(finish)
            return finish
        } catch {
            return nil
        }
    }
}
