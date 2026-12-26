import Foundation
import IsleCore
import OSLog

/// One immutable plan revision, two independent counts. Actual delivery follows
/// completion instants. The calendar denominator follows owned plan dates.
struct WorkWeek: Sendable {
    struct Customer: Sendable {
        let owner: Owner?
        var id: String? { owner?.id }
        let projects: [Project]
        var count: Int { projects.reduce(.zero) { $0 + $1.items.count } }
    }

    struct Project: Sendable {
        let facet: PlanFacet?
        var id: String? { facet?.id }
        let items: [PlanItem]
    }

    private enum Rules {
        static let future = Problem("工作周报只能选择本周或之前的周次。")
        static let empty = Problem("请至少选择一个客户文件夹。")
        static let full = Problem("合并周报最多选择 \(PlanPolicy.maxPreferences) 个客户文件夹。")
        static func customers(_ count: Int) -> String { "已选 \(count) 个客户" }
    }

    let start: Date
    let end: Date
    let opened: Date
    let filter: OmniTodayIndex.Filter
    let reportFolders: Set<String>?
    let scope: String
    let completed: [PlanItem]
    let completedIDs: Set<UUID>
    let groups: [Customer]
    let stats: PlanStats
    let carried: Int
    let unscheduled: Int
    let overdue: [PlanItem]
    let upcoming: [PlanItem]
    let weeklyFocus: [PlanItem]

    typealias Owner = (id: String, name: String)
    private let owners: [String: Owner]
    private let highlightPaths: [String: String]

    /// Local selection only. Use the directory's ordinal for equal paths,
    /// never expose these labels to the report or writing material.
    func highlightPath(for item: PlanItem) -> String {
        guard let project = item.project else { return OmniSyncUI.inbox }
        return highlightPaths[project.id] ?? project.fullName
    }

    /// A report can add pending sections after it opens. Give it only the
    /// leaf name and stable key, never a path or a picker label containing IDs.
    func customer(for item: PlanItem) -> (id: String, name: String)? {
        item.project.flatMap { owners[$0.id] }
    }

    /// Rebuild first-visible order after selection, keeping the immutable
    /// weekly totals independent of which achievements the draft highlights.
    func highlightedGroups(_ ids: Set<UUID>?) throws -> [Customer] {
        try Task.checkCancellation()
        guard let ids else { return groups }
        guard ids.count <= PlanPolicy.maxItems, ids.isSubset(of: completedIDs) else { throw PlanReport.Format.stale }
        if ids.isEmpty { return [] }
        if ids.count == completed.count { return groups }
        let visible = try completed.filter {
            try Task.checkCancellation()
            return ids.contains($0.id)
        }
        return try Self.group(visible, owners: owners)
    }

    static func validateFolders(_ reportFolders: Set<String>?, filter: OmniTodayIndex.Filter) throws {
        guard let reportFolders else { return try filter.validateSources() }
        guard !reportFolders.isEmpty else { throw Rules.empty }
        guard reportFolders.count <= PlanPolicy.maxPreferences else { throw Rules.full }
        guard filter.folderID == nil, filter.project != .inbox, reportFolders.allSatisfy(TaskLinkPolicy.validID)
        else { throw OmniFolderIndex.unavailable }
    }

    static func make(items: [PlanItem], catalog: OmniCatalog, filter: OmniTodayIndex.Filter,
                     start: Date, now: Date, workScope: PlanWorkScope = .init(),
                     reportFolders: Set<String>? = nil, focusIDs: [UUID] = []) throws -> Self {
        try Task.checkCancellation()
        try WeekPolicy.validate(start)
        try PlanPolicy.validateDate(now)
        guard start <= now else { throw Rules.future }
        guard let end = WeekPolicy.shift(start, by: WeekPolicy.next),
              let following = WeekPolicy.shift(end, by: WeekPolicy.next) else { throw WeekPolicy.invalidStart }
        try validateFolders(reportFolders, filter: filter)
        let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: workScope)
        let cutoff = min(now, end)
        var completed = [PlanItem](), scheduled = [PlanItem]()
        var overdue = [PlanItem](), upcoming = [PlanItem]()
        var carried = Int.zero, unscheduled = Int.zero
        var projectIDs = Set<String>()
        var completedIDs = Set<UUID>(), paths = [String: String]()
        let orderedFocus = WeekFocusModel.trimmed(focusIDs)
        let focusSet = Set(orderedFocus)
        var focusByID = [UUID: PlanItem]()
        let selected = try index.visitReportItems(filter: filter, reportFolders: reportFolders) { item in
            if focusSet.contains(item.id) { focusByID[item.id] = item }
            let plannedHere = item.planned.map { $0 >= start && $0 < end } ?? false
            if plannedHere { scheduled.append(item) }
            if item.status == .done {
                guard let at = item.completed, at >= start, at < end, at <= now else { return }
                completed.append(item)
                completedIDs.insert(item.id)
                if let id = item.project?.id, paths[id] == nil { paths[id] = index.folders.projectNames[id] }
                if item.planned == nil { unscheduled += 1 }
                else if !plannedHere { carried += 1 }
            } else {
                // A task can be both overdue and rescheduled. Each optional
                // section must still be complete when requested on its own.
                let late = item.due.map { $0 < cutoff } ?? false
                let next = item.planned.map { $0 >= end && $0 < following } ?? false
                guard late || next else { return }
                if late { overdue.append(item) }
                if next { upcoming.append(item) }
            }
            if let id = item.project?.id { projectIDs.insert(id) }
        }
        guard completedIDs.count == completed.count else { throw PlanPolicy.invalid }
        let selection = try WorkDay.scope(for: filter, in: selected)
        let scope: String
        if let reportFolders {
            scope = [filter.sources.label, Rules.customers(reportFolders.count), selection]
                .joined(separator: PlanReport.Format.separator)
        } else {
            scope = filter.folderID == nil ? filter.sources.label + PlanReport.Format.separator + selection : selection
        }
        // Stable sorts retain catalog order for ties. Group order follows the
        // latest delivery, including historical instances of repeating tasks.
        try completed.sort {
            try Task.checkCancellation()
            return ($0.completed ?? .distantPast) > ($1.completed ?? .distantPast)
        }
        try overdue.sort {
            try Task.checkCancellation()
            return ($0.due ?? .distantFuture) < ($1.due ?? .distantFuture)
        }
        try upcoming.sort {
            try Task.checkCancellation()
            return ($0.planned ?? .distantFuture) < ($1.planned ?? .distantFuture)
        }
        let owners = try owners(for: projectIDs, in: catalog, selected: filter.folderID,
                                reportOwners: selected.reportOwners)
        let groups = try group(completed, owners: owners)
        let stats = PlanStats(scheduled)
        let weeklyFocus = orderedFocus.compactMap { focusByID[$0] }
        try Task.checkCancellation()
        Desktop.log.debug("Weekly report prepared, sources \(filter.sources.rawValue, privacy: .public), selected folders \(reportFolders?.count ?? .zero), completed \(completed.count, privacy: .public), overdue \(overdue.count, privacy: .public), upcoming \(upcoming.count, privacy: .public)")
        return Self(start: start, end: end, opened: now, filter: filter, reportFolders: reportFolders, scope: scope,
                    completed: completed, completedIDs: completedIDs, groups: groups, stats: stats, carried: carried,
                    unscheduled: unscheduled, overdue: overdue, upcoming: upcoming, weeklyFocus: weeklyFocus,
                    owners: owners, highlightPaths: paths)
    }

    private static func owners(for ids: Set<String>, in catalog: OmniCatalog,
                               selected: String?, reportOwners: [String: String]?) throws -> [String: Owner] {
        var names = [String: String](), result = [String: Owner]()
        for folder in catalog.folders {
            try Task.checkCancellation()
            names[folder.id] = folder.name
        }
        for project in catalog.projects {
            try Task.checkCancellation()
            guard ids.contains(project.id) else { continue }
            let owner = if let reportOwners { reportOwners[project.id] } else { selected ?? project.folderID }
            guard let id = owner else { continue }
            guard let name = names[id] else { throw OmniFolderIndex.unavailable }
            result[project.id] = (id, name)
        }
        guard reportOwners == nil || result.count == ids.count else { throw OmniFolderIndex.unavailable }
        return result
    }

    private static func group(_ rows: [PlanItem], owners: [String: Owner]) throws -> [Customer] {
        var order = [String?](), projects = [String?: [String?]](), tasks = [String?: [PlanItem]]()
        var customers = [String: Owner]()
        for item in rows {
            try Task.checkCancellation()
            let project = item.project?.id
            let owner = project.flatMap { owners[$0] }
            if projects[owner?.id] == nil {
                order.append(owner?.id)
                if let owner { customers[owner.id] = owner }
            }
            if tasks[project] == nil {
                projects[owner?.id, default: []].append(project)
            }
            tasks[project, default: []].append(item)
        }
        return try order.map { id in
            try Task.checkCancellation()
            guard let keys = projects[id] else { throw PlanPolicy.invalid }
            let nested = try keys.map { key in
                try Task.checkCancellation()
                guard let items = tasks[key], let first = items.first else { throw PlanPolicy.invalid }
                return Project(facet: first.project, items: items)
            }
            return Customer(owner: id.flatMap { customers[$0] }, projects: nested)
        }
    }
}
