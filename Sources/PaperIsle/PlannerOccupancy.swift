import Foundation
import IsleCore

/// A half-open interval index of task reservations, separate from the daily
/// budget. Floating tasks consume budget only. A segmented task never reserves
/// its legacy first-day mirror or its entire estimate as another time block.
struct PlannerOccupancy: Sendable {
    private struct Reservation: Sendable {
        let id: UUID
        let span: DateInterval
    }

    // Longest-running reservations from two distinct tasks in a sorted prefix.
    // A query can discard its own identity without scanning thousands of peers.
    private struct Leaders: Sendable {
        var first: Int?
        var second: Int?

        mutating func add(_ next: Int, in entries: [Reservation]) {
            guard let head = first else { first = next; return }
            let entry = entries[next]
            if entry.span.end > entries[head].span.end {
                if entry.id != entries[head].id { second = head }
                first = next
            } else if entry.id != entries[head].id,
                      second.map({ entries[$0].span.end < entry.span.end }) ?? true {
                second = next
            }
        }
    }

    private let entries: [Reservation]
    private let leaders: [Leaders]
    private let byTask: [UUID: [DateInterval]]
    private let range: DateInterval?

    init(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
         dependencies: [PlanDependency], omniEnabled: Bool, range: DateInterval? = nil) throws {
        let directory = omniEnabled ? catalog : nil
        let scope = try TaskBoardScope(items: items, catalog: directory, version: UUID(), enabled: omniEnabled,
                                       preferences: preferences, dependencies: dependencies, now: .now)
        let occupied = try scope.occupiedTasks(excluding: nil, items: items, catalog: directory, preferences: preferences)
        try self.init(occupied: occupied, settings: preferences.effectiveCapacity, catalog: directory, range: range)
    }

    /// Callers supplying projected items have already resolved the work scope
    /// and parent groups. Their move history is written only after confirmation.
    init(occupied: [PlanItem], settings: PlanCapacitySettings, catalog: OmniCatalog?,
         range: DateInterval? = nil) throws {
        try Task.checkCancellation()
        guard occupied.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try settings.validate()
        if let range { try Self.validate(range) }
        self.range = range
        var seen = Set<UUID>(), blocks = [Reservation](), grouped = [UUID: [DateInterval]]()
        let calendar = PlanPolicy.calendar
        func include(_ span: DateInterval, for id: UUID) throws {
            try Self.validate(span)
            if let range, !CalendarBusyEngine.overlaps(range, span) { return }
            blocks.append(Reservation(id: id, span: span))
            grouped[id, default: []].append(span)
        }
        for item in occupied {
            try Task.checkCancellation()
            guard seen.insert(item.id).inserted else { throw PlanPolicy.invalid }
            guard item.isUnfinished, let day = item.planned else { continue }
            try PlanPolicy.validateDate(day)
            if let parts = item.scheduleParts {
                try item.validateStoredParts()
                for part in parts {
                    if let range {
                        guard let civil = calendar.dateInterval(of: .day, for: part.day) else { throw PlanPolicy.invalid }
                        if !CalendarBusyEngine.overlaps(range, civil) { continue }
                    }
                    try include(part.interval(), for: item.id)
                }
                continue
            }
            guard !GanttScheduleSpan.isMilestone(item, settings: settings) else { continue }
            if let range {
                // A clock in a DST gap on an unrelated day cannot invalidate this search.
                guard let civil = calendar.dateInterval(of: .day, for: day) else { throw PlanPolicy.invalid }
                let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
                    ?? settings.defaultBlockMinutes
                guard PlanCapacitySettings.estimatedRange.contains(minutes) else { throw PlanPolicy.invalid }
                let maximum = TimeInterval(max(minutes, DayTimelineLayout.minBlockMinutes)) * GanttSlotPlan.secondsPerMinute
                guard civil.start < range.end, civil.end.addingTimeInterval(maximum) > range.start else { continue }
            }
            if let span = try PlannerTimeConflicts.fixedBlock(for: item, catalog: catalog, settings: settings) {
                try include(span, for: item.id)
            }
        }
        blocks.sort { $0.span.start == $1.span.start ? $0.span.end < $1.span.end : $0.span.start < $1.span.start }
        var prefixes = [Leaders](), best = Leaders()
        prefixes.reserveCapacity(blocks.count)
        for index in blocks.indices {
            try Task.checkCancellation()
            best.add(index, in: blocks)
            prefixes.append(best)
        }
        entries = blocks
        leaders = prefixes
        byTask = grouped
    }

    func intervals(for id: UUID) -> [DateInterval] { byTask[id] ?? [] }

    private static func validate(_ interval: DateInterval) throws {
        try PlanPolicy.validateDate(interval.start)
        try PlanPolicy.validateDate(interval.end)
        guard interval.start < interval.end else { throw PlanPolicy.invalid }
    }

    static func validated(_ intervals: [DateInterval]) throws -> [DateInterval] {
        guard intervals.count <= PlanSchedulePart.maximumCount else { throw PlanPolicy.invalid }
        try intervals.forEach(validate)
        let targets = intervals.sorted { $0.start < $1.start }
        for (prior, next) in zip(targets, targets.dropFirst()) where prior.end > next.start {
            throw PlanPolicy.invalid
        }
        return targets
    }

    private func window(_ target: DateInterval) -> DateInterval? {
        guard let range else { return target }
        guard CalendarBusyEngine.overlaps(target, range) else { return nil }
        return target.intersection(with: range)
    }

    private func upperBound(_ end: Date) -> Int {
        var low = entries.startIndex, high = entries.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if entries[middle].span.start < end { low = entries.index(after: middle) }
            else { high = middle }
        }
        return low
    }

    /// Earliest intersection in the requested window. Prefix coverage grows
    /// monotonically even when the reservation being edited is excluded.
    func firstOverlap(for interval: DateInterval, excluding source: UUID) throws -> DateInterval? {
        try Task.checkCancellation()
        try Self.validate(interval)
        guard let target = window(interval) else { return nil }
        var low = entries.startIndex
        let limit = upperBound(target.end)
        var high = limit
        while low < high {
            let middle = low + (high - low) / 2
            let best = leaders[middle]
            let candidate = best.first.flatMap { entries[$0].id == source ? best.second : $0 }
            if let candidate, entries[candidate].span.end > target.start { high = middle }
            else { low = entries.index(after: middle) }
        }
        guard low < limit else { return nil }
        return target.intersection(with: entries[low].span)
    }

    func overlaps(for intervals: [DateInterval], excluding source: UUID) throws -> [UUID: [DateInterval]] {
        var result = [UUID: [DateInterval]]()
        for interval in try Self.validated(intervals) {
            try Task.checkCancellation()
            guard let target = window(interval) else { continue }
            var cursor = upperBound(target.end)
            while cursor > entries.startIndex {
                try Task.checkCancellation()
                entries.formIndex(before: &cursor)
                guard let head = leaders[cursor].first, entries[head].span.end > target.start else { break }
                let other = entries[cursor]
                guard other.id != source, other.span.end > target.start,
                      let overlap = target.intersection(with: other.span) else { continue }
                result[other.id, default: []].append(overlap)
            }
        }
        return result.mapValues { $0.sorted { $0.start < $1.start } }
    }
}
