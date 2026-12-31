import Foundation
import IsleCore
import OSLog

/// A single snapshot feeds both sides of the timeline. Borrowed dates and
/// ancestor context are display-only, never additional assignments.
struct GanttProjection: Sendable {
    let projects: [Project]
    let workScope: PlanWorkScope.Resolution

    private enum Policy {
        static let inbox = "收件箱"
        static let separator = ":"
        static let followingYear = 1
    }

    // Local and Markdown tasks can select the same project as a synced task.
    // Only unassigned rows need distinct groups for "无项目" and "收件箱".
    static func projectKey(for item: PlanItem) -> String {
        item.project?.id ?? unassignedKey(for: item.origin)
    }

    static func unassignedKey(for origin: PlanOrigin) -> String {
        let source: PlanOrigin = origin == .omniFocus ? .omniFocus : .local
        return source.rawValue + Policy.separator + PlanProjection.unassigned
    }

    /// A local task retains the path it had when saved. Prefer the current
    /// directory after a rename or move, without rewriting the saved task.
    private static func projectDirectory(_ items: [PlanItem], catalog: OmniCatalog?) throws -> [String: PlanFacet] {
        guard items.contains(where: { $0.origin != .omniFocus && $0.project != nil }) else { return [:] }
        if let catalog {
            // projectFacets validates uniqueness, including empty projects.
            return Dictionary(uniqueKeysWithValues: try catalog.projectFacets().map { ($0.id, $0) })
        }
        // Legacy snapshots and disabled extensions have no directory.
        var current = [String: PlanFacet]()
        for item in items where item.origin == .omniFocus && !item.missing {
            try Task.checkCancellation()
            guard let project = item.project else { continue }
            if let previous = current.updateValue(project, forKey: project.id), previous != project {
                throw PlanPolicy.invalid
            }
        }
        return current
    }

    struct Row: Identifiable, Sendable {
        let item: PlanItem
        let depth: Int
        fileprivate(set) var hasChildren = false
        let planned: Date?
        let effectiveDue: Date?
        let inherited: Bool
        let canMove: Bool
        let canMoveDue: Bool
        let conflict: Bool
        let overdue: Bool
        let scheduleSpan: GanttScheduleSpan?
        let isMilestone: Bool
        let linkedDocumentCount: Int
        var id: UUID { item.id }

        var effectiveDueDay: Date? { effectiveDue.map(PlanPolicy.calendar.startOfDay(for:)) }

        var effectiveHasBuffer: Bool {
            guard let dueDay = effectiveDueDay, let end = scheduleSpan?.estimatedEnd,
                  !conflict, !isMilestone else { return false }
            return PlanPolicy.calendar.compare(dueDay, to: end, toGranularity: .day) == .orderedDescending
        }

        var effectiveOverrunsDue: Bool {
            guard let dueDay = effectiveDueDay, let end = scheduleSpan?.estimatedEnd,
                  !conflict, !isMilestone else { return false }
            return PlanPolicy.calendar.compare(end, to: dueDay, toGranularity: .day) == .orderedDescending
        }

        fileprivate init(_ item: PlanItem, depth: Int, schedule: OmniPlanSchedule?, now: Date,
                         effectiveDue: Date?, access: GanttMove.Access, catalog: OmniCatalog?,
                         settings: PlanCapacitySettings) {
            self.item = item
            self.depth = depth
            let effective = item.status == .done ? nil : schedule
            planned = effective?.day ?? item.planned
            self.effectiveDue = effectiveDue
            inherited = effective?.inherited == true
            // A clipped or filtered subtree is not evidence that a task is a leaf.
            canMove = !inherited && access.canMove(item)
            canMoveDue = !inherited && item.due != nil && access.canSchedule(item)
            let span = GanttScheduleSpan.resolve(for: item, planned: planned, catalog: catalog, settings: settings)
            scheduleSpan = span
            isMilestone = span?.isMilestone == true
            linkedDocumentCount = item.documentKeys.count
            if let planned, let due = effectiveDue {
                conflict = PlanPolicy.calendar.compare(due, to: planned, toGranularity: .day) == .orderedAscending
            } else { conflict = false }
            overdue = item.status != .done && effectiveDue.map { $0 < now } == true
        }

        fileprivate func intersects(_ window: DateInterval) -> Bool {
            if let parts = item.scheduleParts {
                // A gap between reservations is not a scheduled day.
                return window.includesMarker(effectiveDue) || parts.contains { window.includesMarker($0.day) }
            }
            // The due day and estimated duration span both belong to the window.
            if let planned, !conflict {
                let endEdge = [effectiveDue, scheduleSpan?.estimatedEnd].compactMap { $0 }.max() ?? planned
                return planned < window.end && endEdge >= window.start
            }
            return window.includesMarker(planned) || window.includesMarker(effectiveDue)
        }
    }

    struct Project: Identifiable, Sendable {
        let id: String
        fileprivate(set) var title: String
        fileprivate(set) var folderID: String?
        fileprivate(set) var dueDate: Date?
        fileprivate(set) var linkedDocumentCount = Int.zero
        fileprivate(set) var exceedsProjectDue = false
        fileprivate(set) var finished = Int.zero
        fileprivate(set) var total = Int.zero
        fileprivate(set) var rows = [Row]()
        fileprivate(set) var summaryStart: Date?
        fileprivate(set) var summaryEnd: Date?
        fileprivate(set) var inScope = false
        fileprivate var hasOpenWork = false
        var allCompleted: Bool { inScope && !hasOpenWork }

        fileprivate mutating func visit(_ item: PlanItem, depth: Int, context: Context) throws {
            try Task.checkCancellation()
            guard depth < PlanPolicy.maxDepth else { throw PlanArchivePolicy.invalidSync }
            guard context.includes(item) else { return }
            let children = context.tree.children(of: item)
            inScope = true
            // A full progress bar only covers regular leaves. Keep projects
            // with open parents, extra work or work beyond the visible period.
            if item.status != .done { hasOpenWork = true }
            if children.isEmpty && !item.extra {
                total += 1
                if item.status == .done { finished += 1 }
            }
            let row = Row(item, depth: depth, schedule: context.tree.schedules[item], now: context.now,
                          effectiveDue: context.derived.action(for: item.id)?.effectiveDue ?? item.due,
                          access: context.moves, catalog: context.catalog, settings: context.settings)
            let matches = row.intersects(context.interval)
            if matches && !row.conflict, let first = row.planned ?? row.effectiveDue {
                let last = [row.effectiveDue, row.scheduleSpan?.estimatedEnd, first].compactMap { $0 }.max() ?? first
                summaryStart = min(summaryStart ?? first, first, last)
                summaryEnd = max(summaryEnd ?? last, first, last)
            }
            let undated = row.planned == nil && row.effectiveDue == nil && item.completed == nil
            let visible = matches || undated || context.interval.includesMarker(item.completed)
            if children.isEmpty {
                if visible { rows.append(row) }
                return
            }
            // Reserve the parent before walking its subtree. Keep it only
            // for its own markers or to explain an in-range descendant.
            let index = rows.count
            rows.append(row)
            let firstChild = rows.count
            for child in children { try visit(child, depth: depth + 1, context: context) }
            if rows.count > firstChild { rows[index].hasChildren = true }
            else if !visible { rows.removeLast() }
        }
    }

    fileprivate struct Context {
        let tree: OmniTaskTree
        let moves: GanttMove.Access
        let catalog: OmniCatalog?
        let settings: PlanCapacitySettings
        let filter: PlanFilter
        let preferences: PlanPreferences
        let selected: Set<String>
        let customer: OmniFolderIndex.Resolution?
        let tagParents: [String: String]
        let derived: PlanDerivedSnapshot
        let interval: DateInterval
        let now: Date

        func includes(_ item: PlanItem) -> Bool {
            guard filter.source == nil || filter.source == item.origin,
                  customer?.includes(item) ?? true else { return false }
            return PlanProjection.matchesGroup(item, preferences: preferences, selected: selected, tagParents: tagParents)
        }
    }

    static func make(items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences,
                     filter: PlanFilter, interval: DateInterval, now: Date,
                     projectDocuments: [String: [EntryKey]] = [:],
                     dependencies: [PlanDependency] = [], generation: UUID? = nil,
                     derivedSnapshot: PlanDerivedSnapshot? = nil) throws -> Self {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(interval.start)
        // The last week or month can finish in the year after the last
        // valid task date. No individual item may use that extra margin.
        guard interval.duration.isFinite, interval.duration > .zero,
              let upper = PlanPolicy.calendar.date(byAdding: .year, value: Policy.followingYear, to: PlanPolicy.latest),
              interval.end <= upper else { throw PlanPolicy.invalid }
        let selected = try filter.validatedSelection(preferences: preferences)
        let work = try preferences.workScope.resolve(catalog: catalog)
        let derived = try derivedSnapshot ?? PlanDerivedSnapshot(
            items: items, catalog: catalog, preferences: preferences,
            dependencies: dependencies, now: now, generation: generation
        )
        if let generation { try derived.requireCompatible(with: generation) }
        let customer = try filter.customerResolution(in: catalog, work: work)
        var identities = Set<UUID>(), remote = [String: Int]()
        for (offset, item) in items.enumerated() {
            try Task.checkCancellation()
            guard identities.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            // OmniTaskTree validates each live remote row against the catalog.
            if catalog == nil || item.origin != .omniFocus || item.missing { try item.validate() }
            if let id = item.remoteID, remote.updateValue(offset, forKey: id) != nil {
                throw PlanArchivePolicy.invalidSync
            }
        }
        let tree = try OmniTaskTree(catalog: catalog, items: items, includeCancelled: false)
        let directory = try projectDirectory(items, catalog: catalog)
        var tagParents = [String: String]()
        if preferences.group == .tag && !selected.isEmpty && !preferences.collapsed.isEmpty {
            tagParents = try PlanTagTree.scoped(items, catalog: catalog, customer: customer, work: work).parent
        }
        let context = Context(tree: tree, moves: GanttMove.Access(catalog: catalog, items: items),
                              catalog: catalog, settings: preferences.effectiveCapacity,
                              filter: filter, preferences: preferences, selected: selected,
                              customer: customer, tagParents: tagParents, derived: derived,
                              interval: interval, now: now)
        var groups = [String: Project]()
        func appendRoot(_ item: PlanItem) throws {
            // The validated hierarchy requires every descendant to have
            // its root's project. Drop the branch before progress or titles.
            guard !item.missing, item.status.countsAsWork, work.includes(item) else { return }
            // Filtered ancestors stop in visit, so their included descendants enter as roots.
            if let parent = tree.parent(of: item), context.includes(parent) { return }
            let external = item.origin == .omniFocus
            let key = projectKey(for: item)
            let project = directory[key] ?? item.project
            if groups[key] == nil {
                let title = project?.fullName ?? (external ? Policy.inbox : PlanGroup.project.unassigned)
                groups[key] = Project(id: key, title: title)
            } else if (!external || catalog == nil), let project,
                      groups[key]?.title != project.fullName {
                throw PlanPolicy.invalid
            }
            try groups[key]?.visit(item, depth: .zero, context: context)
        }
        for item in items where catalog == nil || item.origin != .omniFocus {
            try Task.checkCancellation()
            try appendRoot(item)
        }
        if let catalog {
            for id in catalog.taskIDs {
                try Task.checkCancellation()
                guard let offset = remote[id] else { throw PlanArchivePolicy.invalidSync }
                try appendRoot(items[offset])
            }
            // Only the validated directory can identify a direct parent.
            // Local task paths may refer to an earlier name or folder.
            for project in catalog.projects {
                try Task.checkCancellation()
                groups[project.id]?.folderID = project.folderID
                groups[project.id]?.dueDate = project.dueDate
            }
        }
        // Compute project deadline breach flags from open rows.
        for key in groups.keys {
            guard let rows = groups[key]?.rows else { continue }
            var links = Set(projectDocuments[key] ?? [])
            for row in rows { links.formUnion(row.item.documentKeys) }
            groups[key]?.linkedDocumentCount = links.count
            guard let pDue = groups[key]?.dueDate else { continue }
            let dueDay = PlanPolicy.calendar.startOfDay(for: pDue)
            let breaches = rows.contains { row in
                row.item.status != .done &&
                    (row.scheduleSpan?.estimatedEnd).map { PlanPolicy.calendar.compare($0, to: dueDay, toGranularity: .day) == .orderedDescending } == true
            }
            groups[key]?.exceedsProjectDue = breaches
        }
        // Allocate same-name ordinals before dropping offscreen projects,
        // so changing the period cannot relabel a project. Never count
        // names from another customer or outside the current selection.
        var paths = [String: [String]]()
        for group in groups.values where group.inScope {
            try Task.checkCancellation()
            paths[group.title, default: []].append(group.id)
        }
        let suffixes = try PlanProjectLabels.distinguish(paths)
        var projects = groups.values.filter { !$0.rows.isEmpty }
        for index in projects.indices {
            try Task.checkCancellation()
            if let suffix = suffixes[projects[index].id] { projects[index].title += suffix }
        }
        try projects.sort {
            try Task.checkCancellation()
            let comparison = $0.title.localizedStandardCompare($1.title)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        PlanArchivePolicy.log.debug("Timeline resolved, projects=\(projects.count), items=\(items.count)")
        return Self(projects: projects, workScope: work)
    }
}

private extension DateInterval {
    func includesMarker(_ date: Date?) -> Bool {
        guard let date else { return false }
        return start <= date && date < end
    }
}
