import Foundation
import IsleCore

/// Project completion covers the whole visible project, including unscheduled
/// and extra tasks. Only dated work spans contribute to the selected week.
struct PlanProjectProgress: Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let path: String
        let finished: Int
        let remaining: [PlanItem]
        let runningIDs: Set<UUID>
        let totalSeconds: Int
        let weekSeconds: Int
        var tasks: [PlanItem] = []
        func status(for item: PlanItem) -> PlanStatus {
            item.displayedStatus(running: runningIDs.contains(item.id))
        }
        var count: Int { finished + remaining.count }
        var rate: String { PlanStats.rate(finished: finished, total: count) }
    }

    let rows: [Row]
    let hierarchy: PlannerListHierarchy
    let dates: String
    let scope: String
    let weekSeconds: Int
    let undatedSeconds: Int
    let nextExecutionChange: Date?

    init(items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
         catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [], now: Date = .now) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard try filter.validatedSelection(preferences: preferences) == filter.selected else {
            throw PlanReport.Format.stale
        }
        try WorkloadScope.validate(items)
        try PlanWorkLog.validate(items)
        try LocalTaskTree.check(items)
        try catalog?.validate(items: items)
        try PlanDependencyValidator.validate(dependencies, items: items)
        let scoped = try DayRoutineModel.inScopeItems(items, catalog: catalog, preferences: preferences, filter: filter)
        let time = filter.hideUnavailable && filter.scope != .review
            ? PlanTimeIndex(items: items, catalog: catalog, dependencies: dependencies) : nil
        let visible = try scoped.items.filter { item in
            try Task.checkCancellation()
            let reference = item.planned ?? scoped.schedules[item]?.day ?? filter.focus
            return DayRoutineModel.visibleForReport(item, referenceDay: reference, time: time, catalog: catalog)
        }
        // Build before selecting unfinished rows so visible completed parents can supply context.
        hierarchy = try PlannerListHierarchy(items: visible, catalog: catalog)
        let paths = try WorkloadScope.paths(for: visible, snapshot: items, catalog: catalog)
        let week = PlanFilter(scope: .week, focus: filter.focus)
        let bounds = week.interval
        guard bounds.start < bounds.end else { throw PlanPolicy.invalid }
        let period = DateInterval(start: bounds.start, end: max(bounds.start, min(now, bounds.end)))
        dates = week.title
        var labels = [filter.customer?.sources.label ?? filter.source?.label ?? PlanReport.Format.scope,
                      DayReportText.selected(filter.selected.count, group: preferences.group)]
        if preferences.workScope.active { labels.append(PlanReport.Format.workScope) }
        if filter.customer != nil { labels.append(DayReportText.selectedCustomer) }
        if time != nil { labels.append(DayReportText.hideUnavailable) }
        scope = labels.joined(separator: PlanReport.Format.separator)

        // Group directly from the archive, never the visual day columns, since
        // a task may appear on several days and match several tags or libraries.
        let projects = Dictionary(grouping: visible) { $0.project?.id ?? PlanProjection.unassigned }
        var values = [Row]()
        var undated = Int.zero
        var nextChange: Date?
        let settings = preferences.effectiveCapacity
        for (id, tasks) in projects {
            var total = Int.zero, weekTotal = Int.zero
            var remaining = [PlanItem]()
            var running = Set<UUID>()
            for task in tasks {
                try Task.checkCancellation()
                if task.isUnfinished {
                    remaining.append(task)
                    let execution = PlanExecution(task, at: now, catalog: catalog, settings: settings)
                    if execution.status == .doing { running.insert(task.id) }
                    if let change = execution.nextChange, change > now {
                        nextChange = min(nextChange ?? change, change)
                    }
                }
                let actual = task.actualSeconds
                total += actual
                undated += task.workLog?.undatedSeconds ?? actual
                weekTotal += task.workLog?.seconds(in: period) ?? .zero
            }
            values.append(Row(id: id, path: paths[id] ?? PlanGroup.project.unassigned,
                              finished: tasks.count - remaining.count,
                              remaining: remaining.sorted { Self.pendingOrder($0, $1, running: running) },
                              runningIDs: running,
                              totalSeconds: total, weekSeconds: weekTotal,
                              tasks: tasks))
        }
        rows = try values.sorted { left, right in
            try Task.checkCancellation()
            if left.weekSeconds != right.weekSeconds { return left.weekSeconds > right.weekSeconds }
            if left.remaining.count != right.remaining.count { return left.remaining.count > right.remaining.count }
            let order = left.path.localizedStandardCompare(right.path)
            return order == .orderedSame ? left.id < right.id : order == .orderedAscending
        }
        weekSeconds = rows.reduce(.zero) { $0 + $1.weekSeconds }
        undatedSeconds = undated
        nextExecutionChange = nextChange
    }

    private static func pendingOrder(_ left: PlanItem, _ right: PlanItem, running: Set<UUID>) -> Bool {
        let lhs = running.contains(left.id), rhs = running.contains(right.id)
        if lhs != rhs { return lhs }
        if left.due != right.due { return (left.due ?? .distantFuture) < (right.due ?? .distantFuture) }
        if left.planned != right.planned { return (left.planned ?? .distantFuture) < (right.planned ?? .distantFuture) }
        return left.id.uuidString < right.id.uuidString
    }
}
