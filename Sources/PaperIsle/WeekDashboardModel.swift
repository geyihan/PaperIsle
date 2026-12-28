import Foundation

/// Use the independent assignments from PlanProjection.rows. Parent rows added
/// for navigation are never a second assignment. A display filter does not
/// narrow the statistics, change the report or recompute capacity.
enum WeekPlanBreakdown: String, Identifiable, Hashable, Sendable {
    case finished = "本周完成", running = "进行中", waiting = "未开始"
    case overdue = "已超期", extra = "临时完成", load = "时间负荷"
    case onTime = "按时", delayed = "延期"
    case conflicts = "时间冲突"

    var id: Self { self }

    func matches(_ item: PlanItem) -> Bool {
        matches(item, today: .now)
    }

    func matches(_ item: PlanItem, today: Date, runningIDs: Set<UUID> = [],
                 conflicts: WeekConflictSummary = .init()) -> Bool {
        guard !item.missing, item.status.countsAsWork else { return false }
        switch self {
        case .finished: return !item.extra && item.status == .done
        case .running, .waiting:
            guard !item.extra, item.isUnfinished else { return false }
            let status = item.displayedStatus(running: runningIDs.contains(item.id))
            return self == .running ? status == .doing : status == .todo
        case .extra: return item.extra && item.status == .done
        case .overdue:
            return PlanCalendarMark(item: item, today: today).plannedOverdueDays(isContext: false) != nil
        case .load: return item.isUnfinished && item.planned != nil
        case .conflicts: return item.isUnfinished && conflicts.first[item.id] != nil
        case .onTime: return PlanStats([item]).onTime > .zero
        // A task may have several delays. Show that task only once.
        case .delayed: return !item.moves.isEmpty && PlanStats([item]).delayed > .zero
        }
    }
}

struct WeekDashboardOverdue {
    private(set) var count = 0
    private(set) var longest = 0

    init(rows: [PlanItem], today: Date) {
        guard today.timeIntervalSinceReferenceDate.isFinite else { return }
        // One day boundary per refresh. Convert only the earliest slip into a
        // day count, using the same civil calendar as the row's overdue mark.
        let calendar = PlanPolicy.calendar
        let boundary = calendar.startOfDay(for: today)
        var earliest = boundary
        for item in rows where item.isUnfinished {
            guard let day = item.lastScheduledDay,
                  day.timeIntervalSinceReferenceDate.isFinite, day < boundary else { continue }
            count += 1
            earliest = min(earliest, day)
        }
        longest = calendar.dateComponents([.day], from: calendar.startOfDay(for: earliest), to: boundary).day ?? .zero
    }
}

/// Sum the net capacity of each day. Calendar overlaps and mirrored task
/// events have already been reconciled upstream by the daily engine.
struct WeekDashboardLoad: Sendable {
    let days: [DayCapacitySummary]

    init(start: Date, capacities: [Date: DayCapacitySummary]) {
        guard (try? WeekPolicy.validate(start)) != nil else { days = []; return }
        let calendar = PlanPolicy.calendar
        var week = [DayCapacitySummary]()
        for offset in 0..<PlanPolicy.weekDays {
            guard let date = calendar.date(byAdding: .day, value: offset, to: start),
                  let day = capacities[calendar.startOfDay(for: date)], day.date == calendar.startOfDay(for: date),
                  Self.valid(day),
                  week.isEmpty || day.mode == week.first?.mode else {
                days = []
                return
            }
            week.append(day)
        }
        days = week
    }

    private static func valid(_ day: DayCapacitySummary) -> Bool {
        // Settings constrain the global limit. A short window can reduce an
        // individual day below that minimum. On closed days both limits are 0.
        let closed = day.dailyWorkMinutes == .zero
        return (.zero...PlanCapacitySettings.workMinutesRange.upperBound).contains(day.dailyWorkMinutes) &&
        (closed ? day.dailyCountLimit == .zero && day.meetingMinutes == .zero :
            WorkloadPolicy.capacityRange.contains(day.dailyCountLimit)) &&
        (.zero...PlanClock.minutesPerDay).contains(day.meetingMinutes) &&
        day.availableMinutes == max(.zero, day.dailyWorkMinutes - day.meetingMinutes) &&
        (.zero...PlanPolicy.maxItems).contains(day.scheduledCount) &&
        (.zero...day.scheduledCount).contains(day.unestimatedCount) &&
        (.zero...PlanPolicy.maxItems * PlanCapacitySettings.estimatedRange.upperBound).contains(day.scheduledMinutes)
    }

    var byCount: Bool { days.first?.mode == .count }
    var scheduled: Int { days.reduce(.zero) { $0 + $1.scheduledCount } }
    var unestimated: Int { days.reduce(.zero) { $0 + $1.unestimatedCount } }
    var overloadedDays: Int { days.lazy.filter(\.isOverloaded).count }
    var used: Int { byCount ? scheduled : days.reduce(.zero) { $0 + $1.scheduledMinutes } }
    var limit: Int { days.reduce(.zero) { $0 + (byCount ? $1.dailyCountLimit : $1.availableMinutes) } }
    var lacksEstimates: Bool { !byCount && unestimated > .zero && unestimated == scheduled }

    var fraction: Double? {
        guard limit > .zero, !lacksEstimates else { return nil }
        return Double(used) / Double(limit)
    }
}
