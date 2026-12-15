import Foundation
import IsleCore
import OSLog

extension PlanWorkScope {
    /// Global changes and visible Gantt rows have different denominators.
    /// Never infer one from the other (undated, folded and inherited rows).
    struct Impact: Sendable {
        private enum Label { static let inbox = "收件箱" }

        enum Direction: String, Sendable {
            case hide = "隐藏", restore = "恢复"
        }

        struct Delta: Sendable {
            private(set) var hidden = Int.zero, restored = Int.zero
            var total: Int { hidden + restored }
            mutating func record(_ action: Direction) {
                switch action {
                case .hide: hidden += 1
                case .restore: restored += 1
                }
            }
        }

        enum Cause: Sendable {
            case project, folder(Choice), inclusion, unavailable, filter
        }

        struct Entry: Identifiable, Sendable {
            let id: UUID
            let title: String
            let origin: PlanOrigin
            let direction: Direction
        }

        struct Group: Identifiable, Sendable {
            let id: String
            let title: String
            let cause: Cause
            // A filter can change individual rows without removing the group.
            let direction: Direction?
            var entries = [Entry]()
        }

        struct Chart: Sendable {
            struct Counts: Sendable {
                let projects: Int
                let tasks: Int
                let unavailable: Bool
            }
            let title: String
            let before: Counts
            let after: Counts
            let groups: [Group]
        }

        let current: Delta
        let next: Delta
        let total: Delta
        let groups: [Group]
        let chart: Chart?

        init(items: [PlanItem], catalog: OmniCatalog?, directory: Directory, preferences: PlanPreferences,
             draft: PlanWorkScope, prior: Resolution, target: Resolution, week: DateInterval, now: Date,
             context: GanttContext?, hidden: String, zone: TimeZone) throws {
            let following = PlanFilter(scope: .week, focus: week.end).interval
            guard following.start == week.end, following.end > following.start else { throw PlanWorkScope.stale }
            let rules = Rules(initial: preferences.workScope, draft: draft, prior: prior, target: target,
                              folders: Dictionary(uniqueKeysWithValues: directory.folders.map { ($0.id, $0) }))
            let labels = Dictionary(uniqueKeysWithValues: directory.projects.map { ($0.id, $0.title) })
            var current = Delta(), next = Delta(), total = Delta(), groups = [String: Group]()
            for item in items {
                try Task.checkCancellation()
                guard !item.missing, item.status.countsAsWork, prior.includes(item) != target.includes(item) else {
                    continue
                }
                let direction: Direction = target.includes(item) ? .restore : .hide
                if Activity(item, in: week, now: now).present { current.record(direction) }
                if Activity(item, in: following, now: now).present { next.record(direction) }
                total.record(direction)
                let key = GanttProjection.projectKey(for: item)
                if groups[key] == nil {
                    let title = labels[key] ?? (item.origin == .omniFocus ? Label.inbox : PlanGroup.project.unassigned)
                    groups[key] = Group(id: key, title: title, cause: rules.cause(for: key, direction: direction),
                                        direction: direction)
                }
                groups[key]?.entries.append(Entry(id: item.id, title: item.title, origin: item.origin,
                                                    direction: direction))
            }
            self.current = current
            self.next = next
            self.total = total
            self.groups = try Self.sorted(groups)
            chart = try context.map { input in
                try input.validate(preferences: preferences)
                let visibility = try GanttVisibility.decode(hidden)
                let period = try GanttPeriod(focus: input.filter.focus, zoom: input.zoom, now: now, timeZone: zone)
                func snapshot(_ scope: PlanWorkScope, _ resolution: Resolution) throws -> Snapshot {
                    guard !resolution.unavailable else { return Snapshot(unavailable: true) }
                    var config = preferences
                    config.workScope = scope
                    let projection: GanttProjection
                    do {
                        projection = try GanttProjection.make(items: items, catalog: catalog, preferences: config,
                                                              filter: input.filter, interval: period.interval, now: now)
                    } catch let error as Problem {
                        // Confirm a stale customer on the error path only. Other
                        // projection failures must not appear as empty results.
                        guard let customer = input.filter.customer else { throw error }
                        if let catalog, try OmniFolderIndex(catalog: catalog, work: resolution).resolve(customer) != nil {
                            throw error
                        }
                        return Snapshot(unavailable: true)
                    }
                    let listing = try GanttListing(period: period, projection: projection,
                                                   selection: input.selection, visibility: visibility)
                    return try Snapshot(listing: listing)
                }
                let before = try snapshot(preferences.workScope, prior), after = try snapshot(draft, target)
                var changes = [String: Group]()
                try before.diff(against: after, direction: .hide, rules: rules, into: &changes)
                try after.diff(against: before, direction: .restore, rules: rules, into: &changes)
                PlanArchivePolicy.log.debug("Scope Gantt preview, rows before=\(before.tasks.count), after=\(after.tasks.count)")
                return try Chart(title: period.title, before: before.counts, after: after.counts,
                                 groups: Self.sorted(changes))
            }
        }

        private static func sorted(_ groups: [String: Group]) throws -> [Group] {
            try groups.values.sorted {
                try Task.checkCancellation()
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }

        private struct Rules {
            let initial: PlanWorkScope
            let draft: PlanWorkScope
            let prior: Resolution
            let target: Resolution
            let folders: [String: Choice]

            func cause(for key: String, direction: Direction) -> Cause {
                let scope = direction == .hide ? draft : initial
                let blocked = direction == .hide ? target : prior
                if blocked.unavailable { return .unavailable }
                if scope.excludedProjects.contains(key) { return .project }
                if let id = blocked.excludedByFolder[key], let folder = folders[id] { return .folder(folder) }
                let id = GanttVisibility.canHide(key) ? key : nil
                return blocked.allowsProject(id) ? .filter : .inclusion
            }
        }

        /// Keep just the visible identities, names and origins for each side.
        private struct Snapshot {
            let unavailable: Bool
            var projects = [String: String]()
            var tasks = [(id: UUID, project: String, title: String, origin: PlanOrigin)]()
            var taskIDs = Set<UUID>()
            var counts: Chart.Counts {
                .init(projects: projects.count, tasks: tasks.count, unavailable: unavailable)
            }

            init(unavailable: Bool) { self.unavailable = unavailable }

            init(listing: GanttListing) throws {
                unavailable = false
                for line in listing.lines {
                    try Task.checkCancellation()
                    switch line {
                    case .project(let project, _): projects[project.id] = project.title
                    case .task(let row, _):
                        taskIDs.insert(row.id)
                        tasks.append((row.id, GanttProjection.projectKey(for: row.item), row.item.title, row.item.origin))
                    }
                }
            }

            func diff(against other: Snapshot, direction: Direction, rules: Rules,
                      into changes: inout [String: Group]) throws {
                for (key, title) in projects where other.projects[key] == nil {
                    try Task.checkCancellation()
                    changes[key] = Group(id: key, title: title, cause: rules.cause(for: key, direction: direction),
                                         direction: direction)
                }
                for task in tasks where !other.taskIDs.contains(task.id) {
                    try Task.checkCancellation()
                    let key = task.project
                    if changes[key] == nil, let title = projects[key] {
                        changes[key] = Group(id: key, title: title, cause: .filter, direction: nil)
                    }
                    changes[key]?.entries.append(Entry(id: task.id, title: task.title, origin: task.origin,
                                                       direction: direction))
                }
            }
        }
    }
}

private extension PlanWorkScope.GanttContext {
    func validate(preferences: PlanPreferences) throws {
        func valid(_ key: String) -> Bool {
            GanttVisibility.canHide(key) || key == GanttProjection.unassignedKey(for: .local)
                || key == GanttProjection.unassignedKey(for: .omniFocus)
        }
        guard max(selection.projects.count, selection.folded.count, selection.collapsed.count) <= PlanPolicy.maxItems,
              selection.projects.allSatisfy(valid), selection.folded.allSatisfy(valid) else { throw PlanPolicy.invalid }
        _ = try filter.validatedSelection(preferences: preferences)
        try filter.customer?.validate()
        guard filter.customer == nil || filter.source == nil || filter.source == filter.customer?.sources.planOrigin
        else { throw PlanPolicy.invalid }
    }
}
