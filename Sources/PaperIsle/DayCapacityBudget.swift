import Foundation

/// A civil day's time budget, shared by the calendar, move preview and slot search.
/// A new weekly schedule limits deductions to its windows. Existing archives retain
/// their full-day meeting deductions until a weekly schedule is configured.
struct DayCapacityBudget: Sendable {
    let windows: [DateInterval]
    let meetings: [DateInterval]
    let dailyWorkMinutes: Int
    let dailyCountLimit: Int
    let meetingMinutes: Int
    var availableMinutes: Int { max(.zero, dailyWorkMinutes - meetingMinutes) }

    init(day: Date, settings: PlanCapacitySettings, busy: [CalendarBusySpan],
         calendar: Calendar = PlanPolicy.calendar) {
        guard (try? PlanPolicy.validateDate(day)) != nil, (try? settings.validate()) != nil else {
            windows = []
            meetings = []
            dailyWorkMinutes = .zero
            dailyCountLimit = .zero
            meetingMinutes = .zero
            return
        }
        let periods = settings.windows(on: day, calendar: calendar).compactMap { window -> DateInterval? in
            guard let start = window.start.exactDate(on: day, in: calendar.timeZone),
                  let end = window.end.exactDate(on: day, in: calendar.timeZone),
                  start < end else { return nil }
            return DateInterval(start: start, end: end)
        }
        windows = periods
        let occupied = CalendarBusyEngine.clampedIntervals(on: day, spans: busy, calendar: calendar)
        if settings.availabilityWindows == nil {
            dailyWorkMinutes = settings.dailyWorkMinutes
            dailyCountLimit = settings.dailyCountLimit
            meetings = occupied
        } else {
            dailyWorkMinutes = min(settings.dailyWorkMinutes, Self.minutes(periods))
            dailyCountLimit = periods.isEmpty ? .zero : settings.dailyCountLimit
            // Both inputs are ordered and disjoint. Split a lunch-spanning
            // meeting at the break and round only after summing all overlaps.
            meetings = periods.flatMap { period in
                occupied.compactMap { meeting -> DateInterval? in
                    guard CalendarBusyEngine.overlaps(period, meeting) else { return nil }
                    return period.intersection(with: meeting)
                }
            }
        }
        meetingMinutes = Self.minutes(meetings)
    }

    private static func minutes(_ intervals: [DateInterval]) -> Int {
        let seconds = intervals.reduce(TimeInterval.zero) { $0 + $1.duration }
        return min(PlanClock.minutesPerDay, Int((seconds / GanttSlotPlan.secondsPerMinute).rounded()))
    }
}
