import Foundation
import IsleCore
import OSLog

/// With the extension disabled, a validated saved directory can rule out
/// historical occurrences, closed projects and duplicated parent blocks.
/// It cannot contribute a schedule, a duration or any task to the visible set.
enum PlannerOfflineOccupancy {
    static func excluded(items: [PlanItem], catalog: OmniCatalog?) throws -> Set<UUID> {
        guard let catalog else { return [] }
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try catalog.validate(items: items)
        let groups = WeekBaseline.Groups(items: items, catalog: catalog)
        var excluded = Set<UUID>(), parents = Set<String>()
        for item in items where item.origin == .omniFocus && item.isUnfinished {
            try Task.checkCancellation()
            guard groups.includes(item) else { excluded.insert(item.id); continue }
            if let id = item.remoteID, let parent = catalog.parents[id],
               item.planned != nil, item.plannedClock != nil, item.milestone != true {
                parents.insert(parent)
            }
        }
        for item in items where item.origin == .omniFocus {
            if let key = item.remoteID, parents.contains(key) { excluded.insert(item.id) }
        }
        return excluded
    }
}

extension TaskBoardScope {
    /// The board authorizes the task being moved. Occupancy also includes
    /// scheduled groups until an open child has its own date, as in DayCapacityEngine.
    func occupiedTasks(excluding source: UUID?, items: [PlanItem], catalog: OmniCatalog?,
                       preferences: PlanPreferences, excludingStored: Set<UUID> = []) throws -> [PlanItem] {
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
            // An old recurrence cannot take the place of its live parent.
            if let key = child.remoteID, !historicalIDs.contains(key), let parent = directory?.parents[key] {
                remoteGroups.remove(parent)
            }
        }
        return try items.filter { item in
            try Task.checkCancellation()
            guard item.id != source, item.isUnfinished, item.planned != nil, work.includes(item) else { return false }
            if cards[item.reviewIdentity] != nil { return true }
            if item.origin == .local { return localGroups.contains(item.id) }
            guard item.origin == .omniFocus, let key = item.remoteID, TaskLinkPolicy.validID(key),
                  !TaskLinkPolicy.isOccurrenceID(key), !historicalIDs.contains(key) else {
                return false
            }
            // With the extension off the grid still shows locally timed copies
            // and suppresses their calendar mirrors. Reserve only that explicit
            // clock, without using a remote clock or making the task editable.
            if directory == nil {
                return item.plannedClock != nil && item.milestone != true && !excludingStored.contains(item.id)
            }
            guard remoteGroups.contains(key) else { return false }
            let status = item.project.flatMap { statuses[$0.id] }
            return status != .done && status != .dropped
        }
    }
}

/// Check the immutable store snapshot, not the filtered day or week. The UI
/// checks the generation again after this work returns from its background task.
enum PlannerTimeConflicts {
    private static let editParts = Problem("已分段的任务请在任务详情中逐段调整。")

    static func notice(for proposal: DayTimelineTimeProposal, items: [PlanItem], preferences: PlanPreferences,
                       catalog: OmniCatalog?, dependencies: [PlanDependency], omniEnabled: Bool) throws -> String? {
        let directory = omniEnabled ? catalog : nil
        let settings = preferences.effectiveCapacity
        guard let target = try interval(for: proposal, catalog: directory, settings: settings) else { return nil }
        let count = try Self.count(for: [target], source: proposal.item, version: proposal.version, items: items,
                                   preferences: preferences, catalog: directory, dependencies: dependencies,
                                   omniEnabled: omniEnabled)
        return count > .zero ? "与已排期的 \(count) 项任务重叠。其他任务的时间将保持不变。" : nil
    }

    /// Both the existing and proposed schedules can contain many parts.
    /// Report each other task at most once, regardless of how many pairs overlap.
    static func count(for intervals: [DateInterval], source: PlanItem, version: UUID, items: [PlanItem],
                      preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
                      omniEnabled: Bool) throws -> Int {
        try overlaps(for: intervals, source: source, version: version, items: items, preferences: preferences,
                     catalog: catalog, dependencies: dependencies, omniEnabled: omniEnabled).count
    }

    static func overlaps(for intervals: [DateInterval], source: PlanItem, version: UUID, items: [PlanItem],
                         preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
                         omniEnabled: Bool) throws -> [UUID: [DateInterval]] {
        let targets = try PlannerOccupancy.validated(intervals)
        let directory = omniEnabled ? catalog : nil
        let settings = preferences.effectiveCapacity
        try settings.validate()
        let scope = try TaskBoardScope(items: items, catalog: directory, version: version,
                                       enabled: omniEnabled, preferences: preferences, dependencies: dependencies,
                                       now: .now)
        guard source.isUnfinished, scope.cards[source.reviewIdentity]?.item == source else {
            PlanArchivePolicy.log.warning("Rejected time proposal outside the current task scope")
            throw PlanArchivePolicy.stale
        }
        guard let first = targets.first, let last = targets.last else { return [:] }
        let occupied = try scope.occupiedTasks(excluding: source.id, items: items, catalog: directory,
                                               preferences: preferences)
        let index = try PlannerOccupancy(occupied: occupied, settings: settings, catalog: directory,
                                         range: DateInterval(start: first.start, end: last.end))
        let result = try index.overlaps(for: targets, excluding: source.id)
        PlanArchivePolicy.log.debug("Time proposal checked, conflicting tasks=\(result.count, privacy: .public)")
        return result
    }

    /// Calendar and task overlap checks must use the same proposed duration,
    /// including a resize that has not yet been saved.
    static func interval(for proposal: DayTimelineTimeProposal, catalog: OmniCatalog?,
                         settings: PlanCapacitySettings) throws -> DateInterval? {
        guard proposal.item.scheduleParts == nil else { throw editParts }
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

    static func fixedBlock(for item: PlanItem, catalog: OmniCatalog?,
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
