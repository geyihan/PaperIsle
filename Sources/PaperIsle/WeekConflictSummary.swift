import Foundation
import OSLog

/// The week counts assignments, not colliding pairs or blocks. Keep only one
/// intersection per visible assignment, never a hidden title or calendar ID.
struct WeekConflictSummary: Sendable {
    enum Source: String, Sendable {
        case task = "任务"
        case calendar = "日历"
    }

    struct Hit: Sendable {
        let interval: DateInterval
        let source: Source
    }

    enum Coverage: Sendable {
        case tasksOnly, complete, calendarIncomplete, unavailable
    }

    private(set) var first = [UUID: Hit]()
    private(set) var coverage: Coverage = .tasksOnly
    var count: Int { first.count }
    var incomplete: Bool { coverage == .calendarIncomplete || coverage == .unavailable }

    init() {}

    /// EventKit clips the feed to the requested interval and removes mirrors
    /// before returning. Never use an invalid feed as evidence of free time.
    static func checked(_ feed: CalendarBusyFeed.Result, in week: DateInterval) -> CalendarBusyFeed.Result {
        guard feed.status.showsBusy else { return .init(status: feed.status) }
        guard feed.spans.count <= GanttSlotPlan.maxEvents, feed.spans.allSatisfy({
            week.start <= $0.start && $0.start < $0.end && $0.end <= week.end
        }) else {
            PlanArchivePolicy.log.notice("Week rejected invalid calendar intervals")
            return .init(status: .interrupted)
        }
        return feed
    }

    init(request: PlanRequest, rows: [PlanItem], items: [PlanItem], preferences: PlanPreferences,
         catalog: OmniCatalog?, dependencies: [PlanDependency], calendar: CalendarBusyFeed.Result) throws {
        guard request.filter.scope == .week else { return }
        if request.calendarEnabled {
            coverage = calendar.status == .ready ? .complete : .calendarIncomplete
        }
        guard rows.contains(where: { $0.isUnfinished && ($0.plannedClock != nil || $0.origin == .omniFocus) })
        else { return }
        let week = request.filter.interval
        do {
            let index = try PlannerOccupancy(items: items, preferences: preferences, catalog: catalog,
                                             dependencies: dependencies, omniEnabled: request.omniEnabled, range: week)
            let meetings: [DateInterval] = calendar.spans.isEmpty ? [] : request.filter.dates.flatMap {
                CalendarBusyEngine.clampedIntervals(on: $0, spans: calendar.spans)
            }
            for item in rows where item.isUnfinished {
                try Task.checkCancellation()
                for slot in index.intervals(for: item.id) {
                    let start = max(week.start, slot.start), end = min(week.end, slot.end)
                    guard start < end else { continue }
                    let target = DateInterval(start: start, end: end)
                    if let conflict = try index.firstOverlap(for: target, excluding: item.id) {
                        record(conflict, for: item.id, source: .task)
                    }
                    if let conflict = Self.overlap(with: target, meetings: meetings) {
                        record(conflict, for: item.id, source: .calendar)
                    }
                }
            }
            let affected = count
            PlanArchivePolicy.log.debug("Week conflicts checked, affected tasks=\(affected, privacy: .public)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A failed auxiliary check must not prevent opening the calendar.
            first.removeAll()
            coverage = .unavailable
            PlanArchivePolicy.log.notice("Week task occupancy unavailable")
        }
    }

    private mutating func record(_ interval: DateInterval, for id: UUID, source: Source) {
        if let previous = first[id], previous.interval.start <= interval.start { return }
        first[id] = Hit(interval: interval, source: source)
    }

    /// CalendarBusyEngine merges each day into ordered, disjoint intervals.
    /// Binary search avoids scanning every meeting for every task part.
    private static func overlap(with target: DateInterval, meetings: [DateInterval]) -> DateInterval? {
        var lower = meetings.startIndex, upper = meetings.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if meetings[middle].end <= target.start {
                lower = meetings.index(after: middle)
            } else {
                upper = middle
            }
        }
        guard lower < meetings.endIndex, meetings[lower].start < target.end else { return nil }
        return DateInterval(start: max(meetings[lower].start, target.start), end: min(meetings[lower].end, target.end))
    }
}
