import Foundation
import IsleCore
import OSLog

extension PlanWorkScope {
    struct Choice: Identifiable, Sendable {
        let id: String
        let title: String
        let available: Bool
    }

    struct Directory: Sendable {
        let folders: [Choice]
        let projects: [Choice]
    }

    struct GanttContext: Equatable, Sendable {
        let filter: PlanFilter
        let zoom: GanttZoom
        let selection: GanttSelection
    }

    /// Plans and completions are independent. A task with both dates in the
    /// same week still has just one identity in the impact list.
    struct Activity {
        let planned: Bool
        let completed: Bool
        var present: Bool { planned || completed }

        init(_ item: PlanItem, in interval: DateInterval, now: Date) {
            planned = item.planned.map { interval.start <= $0 && $0 < interval.end } ?? false
            completed = item.status == .done && (item.completed.map {
                interval.start <= $0 && $0 < interval.end && $0 <= now
            } ?? false)
        }
    }

    struct Counts: Equatable, Sendable {
        let projects: Int
        let planned: Int
        let completed: Int
        let unfinished: Int
        let unavailable: Bool

        fileprivate init(items: [PlanItem], scope: Resolution, interval: DateInterval, now: Date) throws {
            unavailable = scope.unavailable
            var ids = Set<String>(), plannedItems = [PlanItem](), actual = Int.zero
            for item in items {
                try Task.checkCancellation()
                guard !item.missing, item.status.countsAsWork, scope.includes(item) else { continue }
                let activity = Activity(item, in: interval, now: now)
                guard activity.present else { continue }
                if let id = item.project?.id { ids.insert(id) }
                if activity.planned { plannedItems.append(item) }
                if activity.completed { actual += 1 }
            }
            let stats = PlanStats(plannedItems)
            projects = ids.count
            planned = stats.total
            completed = actual
            unfinished = stats.total - stats.finished
        }
    }

    struct Preview: Sendable {
        let initial: PlanWorkScope
        let draft: PlanWorkScope
        let before: Counts
        let after: Counts
        let week: Date
        let impact: Impact
        fileprivate let token: UUID
    }

    /// Capture one revision and one civil week. Re-check both before applying.
    struct Input: Sendable, Identifiable {
        private enum Labels {
            static let folder = "未找到文件夹", project = "未找到项目"
        }
        let id = UUID()
        let initial: PlanWorkScope
        let proposed: PlanWorkScope?
        let hidden: String
        let version: UUID
        private let preferences: PlanPreferences
        private let gantt: GanttContext?
        private let omni: Bool
        private let items: [PlanItem]
        private let catalog: OmniCatalog?
        private let opened: Date
        private let zone: TimeZone

        @MainActor init(store: PlanStore, omniEnabled: Bool, hidden: String, now: Date = .now,
                        gantt: GanttContext? = nil, proposed: PlanWorkScope? = nil) {
            initial = store.preferences.workScope
            preferences = store.preferences
            self.gantt = gantt
            self.proposed = proposed
            version = store.generation
            items = store.items
            omni = omniEnabled
            catalog = omniEnabled ? store.catalog : nil
            self.hidden = hidden
            opened = now
            zone = .current
        }

        @MainActor func isCurrent(store: PlanStore, omniEnabled: Bool, hidden: String,
                                  gantt: GanttContext? = nil) -> Bool {
            store.issue == nil && store.generation == version && store.preferences.workScope == initial &&
            omniEnabled == omni && self.hidden == hidden && self.gantt == gantt && zone == .current
        }

        func directory() throws -> Directory {
            try Task.checkCancellation()
            try initial.validate()
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            var folders = [String: String](), projects = [String: String]()
            for item in items {
                try Task.checkCancellation()
                guard !item.missing, item.status.countsAsWork, let project = item.project else { continue }
                try project.validate()
                if item.origin == .omniFocus || projects[project.id] == nil {
                    projects[project.id] = project.fullName
                }
            }
            if let catalog {
                let facets = try catalog.directoryFacets(includeFolders: true)
                for folder in facets.folders { folders[folder.id] = folder.fullName }
                for project in facets.projects { projects[project.id] = project.fullName }
            }
            func choices(_ names: [String: String], retaining ids: Set<String>, label: String) throws -> [Choice] {
                var rows = [Choice]()
                for id in Set(names.keys).union(ids) {
                    try Task.checkCancellation()
                    rows.append(Choice(id: id, title: names[id] ?? label, available: names[id] != nil))
                }
                try rows.sort {
                    try Task.checkCancellation()
                    if $0.available != $1.available { return !$0.available }
                    let order = $0.title.localizedStandardCompare($1.title)
                    return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
                }
                return rows
            }
            let manual = (try? GanttVisibility.decode(hidden))?.hidden ?? []
            return try Directory(folders: choices(folders, retaining: initial.includedFolders.union(initial.excludedFolders),
                                                   label: Labels.folder),
                                 projects: choices(projects, retaining: initial.excludedProjects.union(manual),
                                                    label: Labels.project))
        }

        func preview(_ draft: PlanWorkScope) throws -> Preview {
            try Task.checkCancellation()
            try draft.validate()
            try PlanPolicy.validateDate(opened)
            let interval = PlanFilter(scope: .week, focus: opened).interval
            try WeekPolicy.validate(interval.start)
            guard interval.end > opened, zone == .current else { throw PlanWorkScope.stale }
            let options = try directory()
            guard draft.excludedProjects.isSubset(of: Set(options.projects.map(\.id))) else {
                throw PlanWorkScope.invalid
            }
            let prior = try initial.resolve(catalog: catalog, explain: true)
            let target = try draft.resolve(catalog: catalog, explain: true)
            guard !target.unavailable else { throw PlanWorkScope.unavailable }
            let before = try Counts(items: items, scope: prior, interval: interval, now: opened)
            let after = try Counts(items: items, scope: target, interval: interval, now: opened)
            let impact = try Impact(items: items, catalog: catalog, directory: options, preferences: preferences,
                                    draft: draft, prior: prior, target: target, week: interval, now: opened,
                                    context: gantt, hidden: hidden, zone: zone)
            guard zone == .current else { throw PlanWorkScope.stale }
            PlanArchivePolicy.log.debug("Work scope preview, planned before=\(before.planned), after=\(after.planned)")
            return Preview(initial: initial, draft: draft, before: before, after: after, week: interval.start,
                           impact: impact, token: id)
        }

        @MainActor func apply(_ preview: Preview, to store: PlanStore, omniEnabled: Bool,
                              hidden: String, now: Date = .now, gantt: GanttContext? = nil) throws -> Undo {
            try PlanPolicy.validateDate(now)
            guard preview.token == id, preview.initial == initial, preview.draft != initial,
                  isCurrent(store: store, omniEnabled: omniEnabled, hidden: hidden, gantt: gantt),
                  PlanFilter(scope: .week, focus: now).interval.start == preview.week else {
                throw PlanWorkScope.stale
            }
            guard !preview.after.unavailable else { throw PlanWorkScope.unavailable }
            try store.checkRevision(version)
            var next = store.preferences
            next.workScope = preview.draft
            try store.configure(next)
            PlanArchivePolicy.log.info("Applied work scope, included=\(preview.draft.includedFolders.count, privacy: .public), excluded folders=\(preview.draft.excludedFolders.count, privacy: .public), excluded projects=\(preview.draft.excludedProjects.count, privacy: .public)")
            return Undo(version: store.generation, previous: initial, applied: preview.draft)
        }
    }

    struct Undo: Sendable {
        let version: UUID
        fileprivate let previous: PlanWorkScope
        fileprivate let applied: PlanWorkScope

        @MainActor func restore(in store: PlanStore) throws {
            guard store.preferences.workScope == applied else { throw PlanWorkScope.stale }
            try store.checkRevision(version)
            var next = store.preferences
            next.workScope = previous
            try store.configure(next)
            PlanArchivePolicy.log.info("Restored previous work scope")
        }
    }
}
