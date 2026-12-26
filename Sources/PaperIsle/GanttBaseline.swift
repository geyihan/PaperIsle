import Foundation

enum GanttBaselineMode: Equatable, Hashable, Sendable {
    case off
    case originalPlan
    case captured
    case weekSnapshot(Date)

    var label: String {
        switch self {
        case .off: "基线：关"
        case .originalPlan: "基线：初始计划"
        case .captured: "基线：本次快照"
        case .weekSnapshot(let start): "基线：\(start.formatted(Desktop.dateFormat)) 周"
        }
    }
}

struct GanttBaselineMark: Equatable, Sendable {
    let startDay: Date
    let endDay: Date
    /// Positive means delayed by N days relative to baseline; negative means ahead.
    let deltaDays: Int

    var badgeText: String? {
        guard deltaDays != .zero else { return nil }
        return deltaDays > .zero ? "+\(deltaDays)d" : "\(deltaDays)d"
    }
}

/// A disposable comparison for an open chart. Do not create a weekly review
/// or retain task names, external IDs or hidden projects to draw a baseline.
struct GanttBaselineCapture: Sendable {
    let id = UUID()
    let spans: [UUID: GanttScheduleSpan]

    init(listing: GanttListing) {
        var captured = [UUID: GanttScheduleSpan]()
        for line in listing.lines {
            guard case .task(let row, _) = line, row.planned != nil, let span = row.scheduleSpan else { continue }
            captured[row.item.reviewIdentity] = span
        }
        spans = captured
    }
}

enum GanttBaselineEngine {
    /// Resolve baseline markers strictly by exact task identity (`item.original` or
    /// `entry.id == item.reviewIdentity` in a saved `WeekSnapshot`), never by title.
    static func resolve(
        mode: GanttBaselineMode,
        rows: [GanttProjection.Row],
        weeks: [WeekSnapshot],
        capture: GanttBaselineCapture? = nil,
        calendar: Calendar = PlanPolicy.calendar
    ) -> [UUID: GanttBaselineMark] {
        switch mode {
        case .off:
            return [:]
        case .captured:
            guard let capture else { return [:] }
            var map = [UUID: GanttBaselineMark]()
            for row in rows {
                guard let saved = capture.spans[row.item.reviewIdentity] else { continue }
                let current = row.planned.map { calendar.startOfDay(for: $0) } ?? saved.startDay
                let delta = calendar.dateComponents([.day], from: saved.startDay, to: current).day ?? .zero
                map[row.id] = GanttBaselineMark(startDay: saved.startDay, endDay: saved.estimatedEnd, deltaDays: delta)
            }
            return map
        case .originalPlan:
            var map = [UUID: GanttBaselineMark]()
            for row in rows {
                guard let current = row.planned, let original = row.item.original else { continue }
                let origDay = calendar.startOfDay(for: original)
                let currDay = calendar.startOfDay(for: current)
                let delta = calendar.dateComponents([.day], from: origDay, to: currDay).day ?? .zero
                guard delta != .zero else { continue }
                // Only the original start is known, not the original duration.
                let endDay = origDay
                map[row.id] = GanttBaselineMark(startDay: origDay, endDay: endDay, deltaDays: delta)
            }
            return map
        case .weekSnapshot(let start):
            guard let snapshot = weeks.first(where: { calendar.isDate($0.start, inSameDayAs: start) }) else {
                return [:]
            }
            var entryByIdentity = [UUID: WeekEntry]()
            for entry in snapshot.entries {
                entryByIdentity[entry.id] = entry
            }
            var map = [UUID: GanttBaselineMark]()
            for row in rows {
                guard let entry = entryByIdentity[row.item.reviewIdentity],
                      let baseStart = calendar.date(byAdding: .day, value: entry.day, to: snapshot.start) else {
                    continue
                }
                let origDay = calendar.startOfDay(for: baseStart)
                let currDay = row.planned.map { calendar.startOfDay(for: $0) } ?? origDay
                let delta = calendar.dateComponents([.day], from: origDay, to: currDay).day ?? .zero
                let dur = entry.durationDays ?? PlanCapacitySettings.durationDaysRange.lowerBound
                let endDay = calendar.date(byAdding: .day, value: max(0, dur - 1), to: origDay) ?? origDay
                map[row.id] = GanttBaselineMark(startDay: origDay, endDay: endDay, deltaDays: delta)
            }
            return map
        }
    }
}
