import Foundation
import IsleCore
import OSLog

/// Conflicts are compared by their actual spans before a manual override.
/// No task names, meeting names, or event identifiers enter the draft.
struct PlanPartsEditorConflicts: Equatable, Sendable {
    private enum Copy {
        static let task = "已排任务", calendar = "Apple 日历", separator = " · "
        static let midnight = "24:00", list = "、"
        static func total(_ minutes: Int) -> String { "重叠 \(minutes) 分钟" }
    }

    let tasks: Int
    private(set) var incomplete = false
    private var scheduled = [UUID: [DateInterval]]()
    private var busy = [UUID: [DateInterval]]()
    var calendar: Bool { !busy.isEmpty }
    private init(tasks: Int) { self.tasks = tasks }

    var warning: String? {
        var messages = [String]()
        if tasks > .zero { messages.append("与已排期的 \(tasks) 项任务重叠。") }
        if calendar { messages.append(MeetingSchedule.warning + "。") }
        if incomplete { messages.append(MeetingSchedule.unknown) }
        return messages.isEmpty ? nil : messages.joined()
    }

    func detail(for id: UUID) -> String? {
        let reservations = scheduled[id] ?? [], meetings = busy[id] ?? []
        guard !reservations.isEmpty || !meetings.isEmpty else { return nil }
        let spans = Self.merged(reservations + meetings)
        var labels = [String]()
        if !reservations.isEmpty { labels.append(Copy.task) }
        if !meetings.isEmpty { labels.append(Copy.calendar) }
        let ranges = spans.compactMap { span -> String? in
            guard let start = PlanClock(date: span.start), let end = PlanClock(date: span.end) else { return nil }
            let stop: String
            if PlanPolicy.calendar.isDate(span.start, inSameDayAs: span.end) { stop = end.label }
            else if span.end == PlanPolicy.calendar.dateInterval(of: .day, for: span.start)?.end { stop = Copy.midnight }
            else { stop = span.end.formatted(date: .abbreviated, time: .shortened) }
            return start.label + PlannerLayout.rangeSeparator + stop
        }
        let seconds = spans.reduce(TimeInterval.zero) { $0 + $1.duration }
        labels.append(ranges.joined(separator: Copy.list))
        labels.append(Copy.total(Int(ceil(seconds / GanttSlotPlan.secondsPerMinute))))
        return labels.joined(separator: Copy.separator)
    }

    /// Keep each source's intersections visible even if a meeting covers a
    /// different part of the task. Durations are never added to actual work.
    func singleDescription(for id: UUID) -> String? {
        var taskCheck = self
        taskCheck.busy.removeAll()
        taskCheck.incomplete = false
        var calendarCheck = Self(tasks: .zero)
        calendarCheck.busy = busy
        calendarCheck.incomplete = incomplete
        let messages = [taskCheck.warning, taskCheck.detail(for: id),
                        calendarCheck.warning, calendarCheck.detail(for: id)].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: PlanReport.Format.paragraph)
    }

    /// A single time block uses the same comparison as a segment. Remember the
    /// actual intersections, so a changed meeting of equal duration needs a new
    /// decision. Do not keep an EventKit object or any private event metadata.
    static func single(_ target: DateInterval, proposal: DayTimelineTimeProposal, items: [PlanItem],
                       preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
                       omniEnabled: Bool, calendarEnabled: Bool,
                       query: (DateInterval) -> CalendarBusyFeed.Result) throws -> Self {
        let collisions = try PlannerTimeConflicts.overlaps(for: [target], source: proposal.item,
            version: proposal.version, items: items, preferences: preferences, catalog: catalog,
            dependencies: dependencies, omniEnabled: omniEnabled)
        var result = Self(tasks: collisions.count)
        if !collisions.isEmpty { result.scheduled[proposal.item.id] = merged(collisions.values.flatMap { $0 }) }
        guard calendarEnabled else { return result }
        try Task.checkCancellation()
        let feed = query(target)
        try Task.checkCancellation()
        guard feed.status == .ready, feed.spans.count <= GanttSlotPlan.maxEvents else {
            result.incomplete = true
            return result
        }
        var busy = [DateInterval]()
        for span in feed.spans where !span.isAllDay && !span.displayOnly {
            guard target.start <= span.start, span.start < span.end, span.end <= target.end else {
                result.incomplete = true
                continue
            }
            busy.append(DateInterval(start: span.start, end: span.end))
        }
        if !busy.isEmpty { result.busy[proposal.item.id] = merged(busy) }
        return result
    }

    static func check(original: PlanItem, parts: [PlanSchedulePart], version: UUID, items: [PlanItem],
                      preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
                      omniEnabled: Bool, calendarEnabled: Bool, only partID: UUID? = nil,
                      query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> Self {
        try Task.checkCancellation()
        guard original.isUnfinished, original.scheduleParts != nil || !parts.isEmpty else { throw PlanPolicy.invalid }
        var updated = original
        try updated.setScheduleParts(parts)
        let selected = (updated.scheduleParts ?? []).filter { partID == nil || $0.id == partID }
        guard partID == nil || !selected.isEmpty else { throw PlanPolicy.invalid }
        let intervals = try selected.map { try $0.interval() }
        let overlaps = try PlannerTimeConflicts.overlaps(for: intervals, source: original, version: version,
            items: items, preferences: preferences, catalog: catalog, dependencies: dependencies,
            omniEnabled: omniEnabled)
        var result = Self(tasks: overlaps.count)
        let all = Self.merged(overlaps.values.flatMap { $0 })
        for (part, slot) in zip(selected, intervals) {
            try Task.checkCancellation()
            result.scheduled[part.id] = Self.intersections(all, with: slot)
        }
        guard calendarEnabled else { return result }
        let days = Dictionary(grouping: selected) { PlanPolicy.calendar.startOfDay(for: $0.day) }
        for day in days.keys.sorted() {
            try Task.checkCancellation()
            guard let rows = days[day], let first = rows.first, let last = rows.last else { throw PlanPolicy.invalid }
            let range = try DateInterval(start: first.interval().start, end: last.interval().end)
            let feed = query(range)
            try Task.checkCancellation()
            if feed.status != .ready { result.incomplete = true }
            guard feed.status.showsBusy else { break }
            guard feed.spans.count <= GanttSlotPlan.maxEvents else {
                result.incomplete = true
                continue
            }
            var events = [DateInterval]()
            for span in feed.spans where !span.displayOnly && !span.isAllDay {
                guard range.start <= span.start, span.start < span.end, span.end <= range.end else {
                    result.incomplete = true
                    continue
                }
                events.append(DateInterval(start: span.start, end: span.end))
            }
            let merged = Self.merged(events)
            for part in rows {
                result.busy[part.id] = try Self.intersections(merged, with: part.interval())
            }
        }
        if result.incomplete { PlanArchivePolicy.log.notice("Segment calendar check incomplete") }
        return result
    }

    private static func intersections(_ spans: [DateInterval], with slot: DateInterval) -> [DateInterval]? {
        var result = [DateInterval]()
        for span in spans where span.end > slot.start {
            if span.start >= slot.end { break }
            result.append(DateInterval(start: max(slot.start, span.start), end: min(slot.end, span.end)))
        }
        return result.isEmpty ? nil : result
    }

    private static func merged(_ spans: [DateInterval]) -> [DateInterval] {
        var result = [DateInterval]()
        for span in spans.sorted(by: { $0.start < $1.start }) {
            if let last = result.last, span.start <= last.end {
                result[result.index(before: result.endIndex)] = DateInterval(start: last.start, end: max(last.end, span.end))
            } else {
                result.append(span)
            }
        }
        return result
    }
}
