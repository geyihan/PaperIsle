import Foundation

/// Bounded, minute-aligned open windows for one validated day snapshot.
struct TodayOpenWindows: Sendable {
    private enum Policy {
        static let dayLimit = 1
        static let nextMinute: Double = 1
    }
    private struct MinuteMark {
        let date: Date
        let minute: Double
    }

    enum Scope {
        case suggestions, timeline
        var limit: Int { self == .suggestions ? GanttSlotPlan.resultLimit : PlanClock.minutesPerDay }
    }
    let windows: [DateInterval]

    init(days: [GanttSlotPlan.Day], now: Date, scope: Scope = .suggestions) throws {
        try PlanPolicy.validateDate(now)
        guard days.count <= Policy.dayLimit else {
            throw PlanPolicy.invalid
        }
        guard let day = days.first else {
            self.windows = []
            return
        }
        guard day.availableMinutes >= .zero,
              day.gaps.count <= PlanPolicy.maxItems else {
            throw PlanPolicy.invalid
        }

        var result: [DateInterval] = []
        var remaining = day.availableMinutes
        var previousEnd: Date?
        let seconds = GanttSlotPlan.secondsPerMinute

        for gap in day.gaps {
            try Task.checkCancellation()
            try PlanPolicy.validateDate(gap.start)
            try PlanPolicy.validateDate(gap.end)
            guard gap.end > gap.start,
                  gap.duration.isFinite,
                  gap.duration > .zero else {
                throw PlanPolicy.invalid
            }
            if let previousEnd, gap.start < previousEnd {
                throw PlanPolicy.invalid
            }
            previousEnd = gap.end

            guard remaining > .zero,
                  result.count < scope.limit,
                  gap.end > now else {
                continue
            }

            let start = try Self.roundedMinute(max(gap.start, now), rule: .up)
            let end = try Self.roundedMinute(gap.end, rule: .down)
            guard end.minute > start.minute, end.date > start.date else {
                continue
            }

            guard let gapMinutes = Int(exactly: end.minute - start.minute) else { throw PlanPolicy.invalid }
            let usedMinutes = min(gapMinutes, remaining)
            let windowEnd = start.date.addingTimeInterval(Double(usedMinutes) * seconds)
            guard windowEnd > start.date, windowEnd <= end.date else { throw PlanPolicy.invalid }
            result.append(DateInterval(start: start.date, end: windowEnd))
            remaining -= usedMinutes
        }

        self.windows = result
    }

    private static func roundedMinute(_ date: Date, rule: FloatingPointRoundingRule) throws -> MinuteMark {
        let interval = date.timeIntervalSinceReferenceDate
        let seconds = GanttSlotPlan.secondsPerMinute
        guard interval.isFinite, seconds.isFinite, seconds > .zero else {
            throw PlanPolicy.invalid
        }
        var minute = (interval / seconds).rounded(rule)
        var rounded = minute * seconds
        if rule == .up, rounded < interval {
            minute += Policy.nextMinute
            rounded = minute * seconds
        } else if rule == .down, rounded > interval {
            minute -= Policy.nextMinute
            rounded = minute * seconds
        }
        guard minute.isFinite, rounded.isFinite else {
            throw PlanPolicy.invalid
        }
        let adjusted = Date(timeIntervalSinceReferenceDate: rounded)
        if rule == .up {
            guard adjusted >= date else { throw PlanPolicy.invalid }
        } else {
            guard adjusted <= date else { throw PlanPolicy.invalid }
        }
        try PlanPolicy.validateDate(adjusted)
        return MinuteMark(date: adjusted, minute: minute)
    }
}
