import Foundation
import IsleCore
import OSLog

extension TaskBoardScope {
    /// The board authorizes the task being moved. Occupancy also includes
    /// scheduled groups until an open child has its own date, as in DayCapacityEngine.
    func occupiedTasks(excluding source: UUID, items: [PlanItem], catalog: OmniCatalog?,
                       preferences: PlanPreferences) throws -> [PlanItem] {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let directory = enabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: directory)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let statuses = PlanTimeModel.projectStatusMap(catalog: directory)
        var localGroups = Set(items.compactMap(\.localParentID))
        var remoteGroups = Set(directory?.parents.values.map { $0 } ?? [])
        // Check the projected hierarchy. Even a previously undated source
        // will have its own date after this proposal is applied.
        for child in items where child.isUnfinished && (child.planned != nil || child.id == source) {
            try Task.checkCancellation()
            if let parent = child.localParentID { localGroups.remove(parent) }
            if let key = child.remoteID, let parent = directory?.parents[key] { remoteGroups.remove(parent) }
        }
        return try items.filter { item in
            try Task.checkCancellation()
            guard item.id != source, item.isUnfinished, item.planned != nil, work.includes(item) else { return false }
            if cards[item.reviewIdentity] != nil { return true }
            if item.origin == .local { return localGroups.contains(item.id) }
            guard item.origin == .omniFocus, let key = item.remoteID, remoteGroups.contains(key),
                  !TaskLinkPolicy.isOccurrenceID(key), directory?.completionStates?[key]?.past != true else {
                return false
            }
            let status = item.project.flatMap { statuses[$0.id] }
            return status != .done && status != .dropped
        }
    }
}

/// Check the immutable store snapshot, not the filtered day or week. The UI
/// checks the generation again after this work returns from its background task.
enum PlannerTimeConflicts {
    static func notice(for proposal: DayTimelineTimeProposal, items: [PlanItem], preferences: PlanPreferences,
                       catalog: OmniCatalog?, dependencies: [PlanDependency], omniEnabled: Bool) throws -> String? {
        let directory = omniEnabled ? catalog : nil
        let settings = preferences.effectiveCapacity
        guard let target = try interval(for: proposal, catalog: directory, settings: settings) else { return nil }
        let scope = try TaskBoardScope(items: items, catalog: directory, version: proposal.version,
                                       enabled: omniEnabled, preferences: preferences, dependencies: dependencies,
                                       now: .now)
        let source = proposal.item
        guard source.isUnfinished, scope.cards[source.reviewIdentity]?.item == source else {
            PlanArchivePolicy.log.warning("Rejected time proposal outside the current task scope")
            throw PlanArchivePolicy.stale
        }

        let occupied = try scope.occupiedTasks(excluding: source.id, items: items, catalog: directory,
                                               preferences: preferences)
        var count = 0
        for other in occupied {
            try Task.checkCancellation()
            guard let day = other.planned, !GanttScheduleSpan.isMilestone(other, settings: settings) else { continue }
            // Avoid resolving an unrelated clock in a DST gap. The latest
            // possible start, including remote seconds, is before day.end.
            guard let civil = PlanPolicy.calendar.dateInterval(of: .day, for: day) else { throw PlanPolicy.invalid }
            guard civil.start < target.end else { continue }
            let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: other, catalog: directory)
                ?? settings.defaultBlockMinutes
            let longest = TimeInterval(max(minutes, DayTimelineLayout.minBlockMinutes)) * GanttSlotPlan.secondsPerMinute
            guard civil.end.addingTimeInterval(longest) > target.start,
                  let busy = try fixedBlock(for: other, catalog: directory, settings: settings),
                  CalendarBusyEngine.overlaps(target, busy) else { continue }
            count += 1
        }
        PlanArchivePolicy.log.debug("Time proposal checked, conflicting tasks=\(count, privacy: .public)")
        return count > .zero ? "与已排期的 \(count) 项任务重叠。其他任务的时间将保持不变。" : nil
    }

    /// Calendar and task overlap checks must use the same proposed duration,
    /// including a resize that has not yet been saved.
    static func interval(for proposal: DayTimelineTimeProposal, catalog: OmniCatalog?,
                         settings: PlanCapacitySettings) throws -> DateInterval? {
        guard let clock = proposal.targetClock else { return nil }
        try settings.validate()
        var moved = proposal.item
        moved.planned = proposal.targetDay
        moved.plannedClock = clock
        if let minutes = proposal.targetEstimatedMinutes {
            guard PlanCapacitySettings.estimatedRange.contains(minutes) else { throw PlanPolicy.invalid }
            // OmniFocus duration changes are optional in the following sheet.
            // A local-only move keeps the old duration even after a resize.
            let current = PlanTimeModel.effectiveEstimatedMinutes(for: moved, catalog: catalog)
                ?? settings.defaultBlockMinutes
            moved.estimatedMinutes = moved.origin == .omniFocus ? max(minutes, current) : minutes
        }
        try moved.validate()
        return try fixedBlock(for: moved, catalog: catalog, settings: settings)
    }

    private static func fixedBlock(for item: PlanItem, catalog: OmniCatalog?,
                                   settings: PlanCapacitySettings) throws -> DateInterval? {
        guard let block = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings) else { return nil }
        // Match GanttSlotPlan. Work spread over multiple days reserves later
        // days' capacity, but only the first day has a fixed clock.
        guard GanttScheduleSpan.durationDays(for: item, catalog: catalog,
                                             dailyWorkMinutes: settings.dailyWorkMinutes) > 1 else { return block }
        guard let day = PlanPolicy.calendar.dateInterval(of: .day, for: block.start) else { throw PlanPolicy.invalid }
        return DateInterval(start: block.start, end: min(block.end, day.end))
    }
}
