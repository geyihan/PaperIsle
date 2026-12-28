import Foundation
import IsleCore
import OSLog

/// One count per other task, even if several pairs of reservations overlap.
/// Calendar reads only cover the edited days and use the normal mirror exclusions.
struct PlanPartsEditorConflicts: Equatable, Sendable {
    let tasks: Int
    private(set) var calendar = false
    private(set) var incomplete = false

    var warning: String? {
        var messages = [String]()
        if tasks > .zero { messages.append("与已排期的 \(tasks) 项任务重叠。") }
        if calendar { messages.append(MeetingSchedule.warning + "。") }
        if incomplete { messages.append(MeetingSchedule.unknown) }
        return messages.isEmpty ? nil : messages.joined()
    }

    static func check(original: PlanItem, parts: [PlanSchedulePart], version: UUID, items: [PlanItem],
                      preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
                      omniEnabled: Bool, calendarEnabled: Bool,
                      query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> Self {
        try Task.checkCancellation()
        guard original.isUnfinished, original.scheduleParts != nil || !parts.isEmpty else { throw PlanPolicy.invalid }
        var updated = original
        try updated.setScheduleParts(parts)
        let intervals = try (updated.scheduleParts ?? []).map { try $0.interval() }
        let count = try PlannerTimeConflicts.count(for: intervals, source: original, version: version,
            items: items, preferences: preferences, catalog: catalog, dependencies: dependencies,
            omniEnabled: omniEnabled)
        var result = Self(tasks: count)
        guard calendarEnabled else { return result }
        let days = Dictionary(grouping: intervals) { PlanPolicy.calendar.startOfDay(for: $0.start) }
        for day in days.keys.sorted() {
            try Task.checkCancellation()
            guard let slots = days[day], let first = slots.first, let last = slots.last else { throw PlanPolicy.invalid }
            let range = DateInterval(start: first.start, end: last.end)
            let feed = query(range)
            try Task.checkCancellation()
            if feed.status != .ready { result.incomplete = true }
            guard feed.status.showsBusy else { break }
            guard feed.spans.count <= GanttSlotPlan.maxEvents else {
                result.incomplete = true
                continue
            }
            for span in feed.spans where !span.displayOnly && !span.isAllDay {
                guard range.start <= span.start, span.start < span.end, span.end <= range.end else {
                    result.incomplete = true
                    continue
                }
                let busy = DateInterval(start: span.start, end: span.end)
                if slots.contains(where: { CalendarBusyEngine.overlaps($0, busy) }) { result.calendar = true }
            }
        }
        if result.incomplete { PlanArchivePolicy.log.notice("Segment calendar check incomplete") }
        return result
    }
}
