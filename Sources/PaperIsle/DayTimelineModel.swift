import Foundation
import CoreGraphics
import OSLog

enum DayTimelineZoom: CGFloat, CaseIterable, Identifiable, Sendable {
    case compact = 40
    case normal = 60
    case expanded = 90

    var id: CGFloat { rawValue }
    var hourHeight: CGFloat { rawValue }
    var gridStepMinutes: Int { self == .compact ? 30 : 15 }
    var label: String {
        switch self {
        case .compact: "紧凑"
        case .normal: "标准"
        case .expanded: "宽松"
        }
    }
}

struct DayTimelineBlock: Identifiable, Equatable, Sendable {
    /// Segment identifiers are unique within one task. SwiftUI scroll anchors
    /// must also distinguish two tasks containing the same segment identifier.
    struct GridID: Hashable, Sendable {
        let taskID: UUID
        let partID: UUID?
    }

    struct Part: Equatable, Sendable {
        let id: UUID
        let number: Int
        let count: Int

        var counter: String { "\(number)/\(count)" }
        var label: String { "第 \(number) 段，共 \(count) 段" }
    }

    var id: UUID { part?.id ?? item.id }
    var gridID: GridID { GridID(taskID: item.id, partID: part?.id) }
    /// One calendar receipt per task. Never offer to export a later segment
    /// when CalendarTaskMove can only write the first one.
    var showsCalendarAction: Bool {
        guard let part else { return true }
        return item.scheduleParts?.first?.id == part.id
    }
    let item: PlanItem
    let part: Part?
    let startMinute: Int
    let durationMinutes: Int
    let isEstimated: Bool
    let column: Int
    let columnCount: Int
    let exceedsDue: Bool
    let overlappingMeetings: [String]
    let availability: PlanAvailability
    var overlapsVisibleTask = false

    var endMinute: Int { min(PlanClock.minutesPerDay, startMinute + durationMinutes) }
    var startClock: PlanClock { PlanClock(hour: startMinute / 60, minute: startMinute % 60) }
    var endClock: PlanClock {
        let clamped = min(PlanClock.minutesPerDay - 1, max(startMinute, endMinute))
        return PlanClock(hour: clamped / 60, minute: clamped % 60)
    }
    var timeRangeLabel: String {
        let endText = endMinute >= PlanClock.minutesPerDay
            ? "24:00"
            : String(format: "%02d:%02d", endMinute / 60, endMinute % 60)
        return "\(startClock.label)–\(endText)"
    }
}

struct DayTimelineMeetingBlock: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let startMinute: Int
    let endMinute: Int
    var color: PlaceRGB? = nil
    var displayOnly = false

    var durationMinutes: Int { max(1, endMinute - startMinute) }
}

struct DayTimelineSnapshot: Equatable, Sendable {
    let date: Date
    let timedBlocks: [DayTimelineBlock]
    let untimedItems: [PlanItem]
    let allDayMeetings: [CalendarBusySpan]
    let meetingBlocks: [DayTimelineMeetingBlock]

    func firstGridID(for taskID: UUID) -> DayTimelineBlock.GridID? {
        timedBlocks.first { $0.item.id == taskID }?.gridID
    }
}

enum DayTimelineLayout {
    static let snapMinutes = 15
    static let minBlockMinutes = 15

    static func y(forMinute minute: Int, hourHeight: CGFloat) -> CGFloat {
        CGFloat(max(0, min(PlanClock.minutesPerDay, minute))) * hourHeight / 60.0
    }

    static func height(forDuration minutes: Int, hourHeight: CGFloat) -> CGFloat {
        max(CGFloat(minBlockMinutes) * hourHeight / 60.0, CGFloat(minutes) * hourHeight / 60.0)
    }

    /// A short segment can be immediately followed by another one. Do not
    /// expand it to the legacy minimum height and cover the next hit target.
    static func blockHeight(for block: DayTimelineBlock, hourHeight: CGFloat, preview: Int? = nil) -> CGFloat {
        if block.part != nil { return y(forMinute: preview ?? block.durationMinutes, hourHeight: hourHeight) }
        return height(forDuration: preview ?? block.durationMinutes, hourHeight: hourHeight)
    }

    static func snappedMinute(forY y: CGFloat, hourHeight: CGFloat, step: Int = snapMinutes) -> Int {
        guard hourHeight.isFinite, hourHeight > .zero, y.isFinite, step > .zero else { return .zero }
        let minutes = y / hourHeight * CGFloat(PlanClock.minutesPerHour)
        let raw = Int(max(.zero, min(CGFloat(PlanClock.minutesPerDay), minutes)).rounded())
        let snapped = (raw / step) * step
        return max(.zero, min(PlanClock.minutesPerDay - minBlockMinutes, snapped))
    }

    static func snappedDuration(
        deltaY: CGFloat,
        initialMinutes: Int,
        startMinute: Int,
        hourHeight: CGFloat,
        step: Int = snapMinutes
    ) -> Int {
        let day = PlanClock.minutesPerDay
        let maxAllowed = max(minBlockMinutes, day - max(.zero, min(day, startMinute)))
        let initial = max(minBlockMinutes, min(day, initialMinutes))
        guard hourHeight.isFinite, hourHeight > .zero, deltaY.isFinite, (.zero...day).contains(step), step > .zero
        else { return min(maxAllowed, initial) }
        let minutes = deltaY / hourHeight * CGFloat(PlanClock.minutesPerHour)
        let delta = Int(max(-CGFloat(day), min(CGFloat(day), minutes)).rounded())
        let rounded = Int((Double(initial + delta) / Double(step)).rounded()) * step
        return max(minBlockMinutes, min(maxAllowed, rounded))
    }

    private enum Seconds { static let perMinute = 60 }
    private static func civilMinute(_ date: Date, end: Date, roundUp: Bool, calendar: Calendar) -> Int {
        if date >= end { return PlanClock.minutesPerDay }
        let time = calendar.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let extra = roundUp && (time.second != .zero || time.nanosecond != .zero)
        return (time.hour ?? .zero) * PlanClock.minutesPerHour + (time.minute ?? .zero) + (extra ? 1 : 0)
    }

    /// Preserve named inputs. System calendars supply only anonymous spans.
    /// Two sorted endpoints let each task count [start, end) conflicts without
    /// scanning the entire calendar or copying a label for every overlap.
    private struct BusyIndex {
        static let anonymous = "日历日程"
        var starts = [Date]()
        var ends = [Date]()
        var named = [(DateInterval, String)]()

        private func prefixCount(_ dates: [Date], while matches: (Date) -> Bool) -> Int {
            var low = dates.startIndex, high = dates.endIndex
            while low < high {
                let mid = low + (high - low) / 2
                if matches(dates[mid]) { low = mid + 1 } else { high = mid }
            }
            return low
        }

        func labels(for block: DateInterval) -> [String] {
            var labels = named.compactMap { CalendarBusyEngine.overlaps(block, $0.0) ? $0.1 : nil }
            let count = prefixCount(starts) { $0 < block.end } - prefixCount(ends) { $0 <= block.start }
            if count > .zero {
                labels.append(count == 1 ? Self.anonymous : "\(count) 项" + Self.anonymous)
            }
            return labels
        }
    }

    /// Prefer a manual clock and only reuse a synced time on its original day.
    static func resolvedClock(
        for item: PlanItem,
        on day: Date,
        catalog: OmniCatalog?,
        calendar: Calendar = PlanPolicy.calendar
    ) -> PlanClock? {
        if let clock = item.plannedClock { return clock }
        if item.origin == .omniFocus, let id = item.remoteID,
           let exact = catalog?.plannedDates?[id],
           item.planned.map({ $0 == item.remotePlan }) == true,
           calendar.isDate(exact, inSameDayAs: day) {
            return PlanClock(date: exact, in: calendar.timeZone)
        }
        return nil
    }

    /// The visible start rounds down to a minute. Reserve any remaining
    /// synced seconds at the end, unless the user supplied a local clock.
    static func syncedOffset(for item: PlanItem, start: Date, catalog: OmniCatalog?) throws -> TimeInterval {
        guard item.plannedClock == nil, item.origin == .omniFocus,
              let id = item.remoteID, let exact = catalog?.plannedDates?[id] else { return .zero }
        try PlanPolicy.validateDate(exact)
        let offset = exact.timeIntervalSince(start)
        guard offset >= .zero, offset < TimeInterval(Seconds.perMinute) else { throw PlanPolicy.invalid }
        return offset
    }

    static func build(
        date: Date,
        items: [PlanItem],
        allItems: [PlanItem]? = nil,
        catalog: OmniCatalog?,
        dependencies: [PlanDependency] = [],
        timeIndex: PlanTimeIndex? = nil,
        settings: PlanCapacitySettings = .init(),
        busy: [CalendarBusySpan] = [],
        calendar: Calendar = PlanPolicy.calendar,
        effectiveDues: [UUID: Date] = [:],
        derivedSnapshot: PlanDerivedSnapshot? = nil
    ) -> DayTimelineSnapshot {
        let dayStart = calendar.startOfDay(for: date)
        let dayInterval = calendar.dateInterval(of: .day, for: dayStart)
        let dayEnd = dayInterval?.end ?? dayStart.addingTimeInterval(86_400)

        let allDayMeetings = busy.filter { $0.isAllDay && $0.end > dayStart && $0.start < dayEnd }
        var meetingBlocks = [DayTimelineMeetingBlock]()
        var meetingIntervals = BusyIndex()
        for (index, span) in busy.enumerated() where !span.isAllDay && span.end > span.start {
            let start = max(span.start, dayStart)
            let end = min(span.end, dayEnd)
            guard end > start else { continue }
            // Grid positions are civil minutes. Conflict detection below still uses instants.
            let startMin = civilMinute(start, end: dayEnd, roundUp: false, calendar: calendar)
            let projectedEnd = civilMinute(end, end: dayEnd, roundUp: true, calendar: calendar)
            // A fall-back interval may end at an earlier wall-clock label.
            let elapsed = Int((end.timeIntervalSince(start) / TimeInterval(Seconds.perMinute)).rounded(.up))
            let endMin = projectedEnd > startMin ? projectedEnd : startMin + max(1, elapsed)
            let label = span.title?.clean ?? ""
            let title = label.isEmpty ? BusyIndex.anonymous : label
            meetingBlocks.append(DayTimelineMeetingBlock(
                id: "meeting-\(index)-\(startMin)",
                title: title,
                startMinute: max(0, min(PlanClock.minutesPerDay - 1, startMin)),
                endMinute: max(1, min(PlanClock.minutesPerDay, endMin)), color: span.color,
                displayOnly: span.displayOnly
            ))
            // Keep reference calendars on both grids without indexing them as conflicts.
            guard !span.displayOnly else { continue }
            if label.isEmpty {
                meetingIntervals.starts.append(start)
                meetingIntervals.ends.append(end)
            } else {
                meetingIntervals.named.append((DateInterval(start: start, end: end), title))
            }
        }
        meetingIntervals.starts.sort()
        meetingIntervals.ends.sort()
        meetingBlocks.sort { $0.startMinute == $1.startMinute ? $0.endMinute < $1.endMinute : $0.startMinute < $1.startMinute }

        let universe = allItems ?? items
        let timeData = timeIndex ?? PlanTimeIndex(items: universe, catalog: catalog, dependencies: dependencies)
        let projectStatuses = timeData.statuses
        let blockedByDep = timeData.blocked

        struct RawBlock {
            let item: PlanItem
            let part: DayTimelineBlock.Part?
            let startMinute: Int
            let durationMinutes: Int
            let isEstimated: Bool
            let exceedsDue: Bool
            let overlappingMeetings: [String]
            let availability: PlanAvailability
            var overlapsVisibleTask = false
            var endMinute: Int { min(PlanClock.minutesPerDay, startMinute + durationMinutes) }
        }

        var rawBlocks = [RawBlock]()
        var untimed = [PlanItem]()
        var seenTasks = Set<UUID>()
        var skippedInvalidParts = false

        for item in items where !item.missing && item.status.countsAsWork {
            guard seenTasks.insert(item.id).inserted else { continue }
            func exceedsDue(start: Date, finish: Date) -> Bool {
                guard let due = effectiveDues[item.id] ?? item.due else { return false }
                let bound: Date
                if item.origin != .omniFocus && due == calendar.startOfDay(for: due),
                   let civil = calendar.dateInterval(of: .day, for: due) {
                    bound = civil.end
                } else { bound = due }
                return start >= bound || finish > bound
            }
            let avail = derivedSnapshot?.availability(for: item.id, referenceDay: dayStart, calendar: calendar)
                ?? PlanTimeModel.availability(
                    for: item, referenceDay: dayStart, catalog: catalog,
                    projectStatuses: projectStatuses, blockedByDependency: blockedByDep,
                    calendar: calendar
                )
            if let parts = item.scheduleParts {
                // The task clock mirrors the first segment for compatibility.
                // Never also project that clock or reserve the full estimate.
                guard !parts.isEmpty, parts.count <= PlanSchedulePart.maximumCount else {
                    skippedInvalidParts = true
                    continue
                }
                var seenParts = Set<UUID>()
                for (index, part) in parts.enumerated() {
                    guard seenParts.insert(part.id).inserted else {
                        skippedInvalidParts = true
                        continue
                    }
                    guard part.day >= dayStart, part.day < dayEnd else { continue }
                    guard let interval = try? part.interval(calendar: calendar) else {
                        skippedInvalidParts = true
                        continue
                    }
                    rawBlocks.append(RawBlock(
                        item: item, part: .init(id: part.id, number: index + 1, count: parts.count),
                        startMinute: part.clock.totalMinutes, durationMinutes: part.minutes,
                        isEstimated: true, exceedsDue: exceedsDue(start: interval.start, finish: interval.end),
                        overlappingMeetings: meetingIntervals.labels(for: interval), availability: avail
                    ))
                }
                continue
            }
            guard let clock = resolvedClock(for: item, on: dayStart, catalog: catalog, calendar: calendar) else {
                untimed.append(item)
                continue
            }
            let est = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
            let duration = max(minBlockMinutes, min(PlanClock.minutesPerDay - clock.totalMinutes,
                                                    est ?? settings.defaultBlockMinutes))
            let startDate = clock.exactDate(on: dayStart, in: calendar.timeZone)
                ?? dayStart.addingTimeInterval(TimeInterval(clock.totalMinutes * 60))
            let offset = (try? syncedOffset(for: item, start: startDate, catalog: catalog)) ?? .zero
            let endDate = startDate.addingTimeInterval(TimeInterval(duration * Seconds.perMinute) + offset)
            let blockInterval = DateInterval(start: startDate, end: max(startDate, endDate))

            // Compare the actual reservation, not the part visible before midnight.
            let reserved = max(minBlockMinutes, est ?? settings.defaultBlockMinutes)
            let finish = startDate.addingTimeInterval(TimeInterval(reserved) * TimeInterval(Seconds.perMinute) + offset)
            let conflicts = meetingIntervals.labels(for: blockInterval)
            rawBlocks.append(RawBlock(
                item: item,
                part: nil,
                startMinute: clock.totalMinutes,
                durationMinutes: duration,
                isEstimated: est != nil,
                exceedsDue: exceedsDue(start: startDate, finish: finish),
                overlappingMeetings: conflicts,
                availability: avail
            ))
        }

        if skippedInvalidParts {
            PlanArchivePolicy.log.warning("Skipped invalid schedule parts while projecting the timeline")
        }
        rawBlocks.sort { a, b in
            if a.startMinute != b.startMinute { return a.startMinute < b.startMinute }
            if a.durationMinutes != b.durationMinutes { return a.durationMinutes > b.durationMinutes }
            return a.item.title.localizedStandardCompare(b.item.title) == .orderedAscending
        }

        // The visible column is sorted by start. The longest active reservation
        // identifies each intersecting row in one pass. Completed items and
        // milestones can share a column without reserving time.
        var leader: Int?
        for current in rawBlocks.indices {
            let block = rawBlocks[current]
            guard block.item.isUnfinished, !GanttScheduleSpan.isMilestone(block.item, settings: settings) else { continue }
            if let previous = leader, rawBlocks[previous].endMinute > block.startMinute {
                if rawBlocks[previous].item.id != block.item.id {
                    rawBlocks[previous].overlapsVisibleTask = true
                    rawBlocks[current].overlapsVisibleTask = true
                }
                if rawBlocks[previous].endMinute >= block.endMinute { continue }
            }
            leader = current
        }

        // Greedy interval graph coloring by connected overlapping clusters.
        var placed = [DayTimelineBlock]()
        placed.reserveCapacity(rawBlocks.count)
        var index = Int.zero
        while index < rawBlocks.count {
            var clusterEnd = rawBlocks[index].endMinute
            var end = index + 1
            while end < rawBlocks.count && rawBlocks[end].startMinute < clusterEnd {
                clusterEnd = max(clusterEnd, rawBlocks[end].endMinute)
                end += 1
            }
            let cluster = rawBlocks[index..<end]
            var columnEnds = [Int]()
            var assigned = [(RawBlock, Int)]()
            for block in cluster {
                if let col = columnEnds.firstIndex(where: { $0 <= block.startMinute }) {
                    columnEnds[col] = block.endMinute
                    assigned.append((block, col))
                } else {
                    let col = columnEnds.count
                    columnEnds.append(block.endMinute)
                    assigned.append((block, col))
                }
            }
            let totalColumns = max(1, columnEnds.count)
            for (block, col) in assigned {
                placed.append(DayTimelineBlock(
                    item: block.item,
                    part: block.part,
                    startMinute: block.startMinute,
                    durationMinutes: block.durationMinutes,
                    isEstimated: block.isEstimated,
                    column: col,
                    columnCount: totalColumns,
                    exceedsDue: block.exceedsDue,
                    overlappingMeetings: block.overlappingMeetings,
                    availability: block.availability,
                    overlapsVisibleTask: block.overlapsVisibleTask
                ))
            }
            index = end
        }

        return DayTimelineSnapshot(
            date: dayStart,
            timedBlocks: placed,
            untimedItems: untimed,
            allDayMeetings: allDayMeetings,
            meetingBlocks: meetingBlocks
        )
    }

    static func initialScrollMinute(
        for snapshot: DayTimelineSnapshot,
        isToday: Bool,
        now: Date = .now,
        settings: PlanCapacitySettings = .init(),
        calendar: Calendar = PlanPolicy.calendar
    ) -> Int {
        let workday = max(0, settings.workdayStart.totalMinutes - 30)
        if isToday, let clock = PlanClock(date: now, in: calendar.timeZone) {
            return max(0, min(clock.totalMinutes - 60, workday))
        }
        if let first = snapshot.timedBlocks.first {
            return max(0, min(first.startMinute - 30, workday))
        }
        return workday
    }
}
