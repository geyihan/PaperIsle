import Foundation
import IsleCore

/// A read-only projection of one validated snapshot. The full catalog remains
/// authoritative for write permissions, including parents and past occurrences.
struct OmniTodayIndex: Sendable {
    enum Group: String, CaseIterable, Identifiable, Sendable {
        case overdue = "已逾期", dueToday = "今日截止", running = "进行中"
        case planned = "今日计划", carryover = "上次未完成", completed = "今日完成"
        var id: Self { self }
        var label: String { rawValue }
    }

    enum Project: Codable, Hashable, Sendable { case all, inbox, project(String) }
    enum Tag: Codable, Hashable, Sendable { case all, untagged, tag(String) }

    struct Filter: Codable, Hashable, Sendable {
        var query = ""
        var project: Project = .all
        var tag: Tag = .all
        var folderID: String? = nil
        var sources: CustomerSources = .omni

        func validateSources() throws {
            guard sources == .omni || folderID != nil else { throw OmniFolderIndex.unavailable }
        }

        fileprivate func includes(_ item: PlanItem, projects: Choices) -> Bool {
            if folderID != nil {
                guard let id = item.project?.id, projects.labels[id] != nil else { return false }
            }
            switch project {
            case .all: break
            case .inbox: guard item.project == nil else { return false }
            case .project(let id): guard item.project?.id == id else { return false }
            }
            switch tag {
            case .all: return true
            case .untagged: return item.tags.isEmpty
            case .tag(let id): return item.tags.contains { $0.id == id }
            }
        }
    }

    struct Row: Identifiable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let project: PlanFacet?
        let group: Group
        let parentTitle: String?
        let hasChildren: Bool
        let schedule: OmniPlanSchedule?
        var canInspect = true
        var running = false
        var phase: PlanExecution.Phase?
        var todaySeconds = Int.zero
        var plannedTime: Date? { schedule?.time }
        var planned: Date? { plannedTime ?? schedule?.day }
        var canOpenOmniFocus: Bool { canInspect && item.origin == .omniFocus && !item.missing && item.remoteID != nil }

        // Preserve the stored task for editing and optimistic comparisons.
        // A renamed project is a display change, never a local archive edit.
        var reportItem: PlanItem {
            var result = item
            result.project = project
            return result
        }

        fileprivate static func earlier(_ lhs: Row, _ rhs: Row) -> Bool {
            switch lhs.group {
            case .overdue, .dueToday:
                (lhs.item.due ?? .distantFuture) < (rhs.item.due ?? .distantFuture)
            case .running, .planned:
                (lhs.plannedTime ?? .distantFuture) < (rhs.plannedTime ?? .distantFuture)
            case .carryover:
                (lhs.planned ?? .distantPast) > (rhs.planned ?? .distantPast)
            case .completed:
                (lhs.item.completed ?? .distantPast) > (rhs.item.completed ?? .distantPast)
            }
        }
    }

    /// Resolve directory membership and search once, independently of the
    /// date on which a matching task is displayed or reported.
    struct Selection: Sendable {
        fileprivate let projectChoices: Choices
        fileprivate let tagChoices: Choices
        let folderLabel: String?
        let folderUnavailable: Bool
        let projectUnavailable: Bool
        let tagUnavailable: Bool
        let workScoped: Bool
        let allowsInbox: Bool
        // nil keeps the ordinary single-folder workflow. An empty dictionary
        // is a valid explicit report selection with no matching projects.
        let reportOwners: [String: String]?
        fileprivate let filter: Filter
        fileprivate let term: String
        fileprivate let foundProjects: Set<String>
        fileprivate let foundTags: Set<String>
        fileprivate let includeInbox: Bool

        var unavailable: Bool { folderUnavailable || projectUnavailable || tagUnavailable }
        var projects: [PlanFacet] { projectChoices.options }
        var tags: [PlanFacet] { tagChoices.options }

        fileprivate func includesSource(_ item: PlanItem) -> Bool {
            guard filter.sources.includes(item.origin) else { return false }
            if item.origin == .omniFocus && reportOwners == nil { return true }
            guard let id = item.project?.id else { return false }
            return projectChoices.labels[id] != nil
        }

        // A name can provide context outside the search results or today's
        // sections, but never outside the selected folder, project or tag.
        fileprivate func permits(_ item: PlanItem) -> Bool {
            !unavailable && filter.includes(item, projects: projectChoices)
        }

        fileprivate func matches(_ item: PlanItem, parentTitle: String?) -> Bool {
            permits(item) && matchesQuery(item, parentTitle: parentTitle)
        }

        fileprivate func matchesQuery(_ item: PlanItem, parentTitle: String?) -> Bool {
            return term.isEmpty || item.title.localizedCaseInsensitiveContains(term)
                || parentTitle?.localizedCaseInsensitiveContains(term) == true
                || (item.project.map { foundProjects.contains($0.id) } ?? includeInbox)
                || item.tags.contains { tag in
                    foundTags.contains(tag.id) || (item.origin != .omniFocus && tagChoices.labels[tag.id] == nil &&
                                                    tag.fullName.localizedCaseInsensitiveContains(term))
                }
        }
    }

    struct Page: Sendable {
        fileprivate let groups: [Group: [Row]]
        let selection: Selection
        let nextRefresh: Date
        let hierarchy: PlannerListHierarchy
        // The personal index verifies unique execution IDs before matching.
        // Effort belongs to the day worked, even for tasks completed elsewhere.
        fileprivate(set) var personalSeconds = Int.zero
        var folderLabel: String? { selection.folderLabel }
        var folderUnavailable: Bool { selection.folderUnavailable }
        var projectUnavailable: Bool { selection.projectUnavailable }
        var tagUnavailable: Bool { selection.tagUnavailable }
        var unavailable: Bool { selection.unavailable }
        var completed: Int { rows(in: .completed).count }
        var pending: Int { Group.allCases.reduce(.zero) { $0 + ($1 == .completed ? .zero : rows(in: $1).count) } }
        var projects: [PlanFacet] { selection.projects }
        var tags: [PlanFacet] { selection.tags }

        func rows(in group: Group) -> [Row] { groups[group] ?? [] }
        func group(containing id: UUID) -> Group? {
            Group.allCases.first { rows(in: $0).contains { $0.id == id } }
        }
        func projectLabel(_ id: String) -> String? { selection.projectChoices.labels[id] }
        func tagLabel(_ id: String) -> String? { selection.tagChoices.labels[id] }
    }

    // An item due exactly at now is still due today. Wake strictly after it.
    static let afterDeadline: TimeInterval = 1

    private enum Policy {
        static let query = "今日任务搜索词"
        static let inbox = "收件箱"
    }

    fileprivate struct Choices: Sendable {
        let options: [PlanFacet]
        let labels: [String: String]

        init(_ facets: [PlanFacet], source: OmniFacetList.Source = .directory) throws {
            // Existing picker validation rejects duplicate IDs and disambiguates
            // identical display paths without changing the source names.
            let list = try OmniFacetList(facets, source: source)
            labels = Dictionary(uniqueKeysWithValues: list.entries.map { ($0.id, $0.label) })
            options = try facets.sorted { lhs, rhs in
                try Task.checkCancellation()
                return lhs.path.lexicographicallyPrecedes(rhs.path) {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }
            }
        }

        // Keep the full catalog's ordering and duplicate-name labels. An
        // empty selection is intentionally different from an absent filter.
        init(restricting choices: Self, to ids: Set<String>) throws {
            options = try choices.options.filter {
                try Task.checkCancellation()
                return ids.contains($0.id)
            }
            labels = choices.labels.filter { ids.contains($0.key) }
        }

        func unavailable(_ id: String) throws -> Bool {
            guard TaskLinkPolicy.validID(id) else { throw PlanArchivePolicy.invalidSync }
            return labels[id] == nil
        }

        func matching(_ term: String) throws -> Set<String> {
            guard !term.isEmpty else { return [] }
            var ids = Set<String>()
            for option in options {
                try Task.checkCancellation()
                if option.fullName.localizedCaseInsensitiveContains(term) { ids.insert(option.id) }
            }
            return ids
        }
    }

    private struct Entry: Sendable {
        let item: PlanItem
        let project: PlanFacet?
        var parentTitle: String?
        let hasChildren: Bool
        let schedule: OmniPlanSchedule?
        var canInspect = true

        func row(in group: Group, day: DateInterval) -> Row {
            var displayed = schedule
            if let parts = item.scheduleParts {
                let calendar = PlanPolicy.calendar
                let part = parts.first { $0.displayDay(in: calendar) == day.start } ?? parts.first
                displayed = part.flatMap { segment in
                    guard let date = segment.displayDay(in: calendar) else { return nil }
                    let instant = segment.uses(calendar.timeZone) ? try? segment.interval(calendar: calendar).start : nil
                    return .own(day: date, external: date, instant: instant)
                }
            }
            return Row(item: item, project: project, group: group, parentTitle: parentTitle,
                       hasChildren: hasChildren, schedule: displayed, canInspect: canInspect)
        }
    }

    static func group(for item: PlanItem, schedule: OmniPlanSchedule?, at now: Date, day: DateInterval) -> Group? {
        // DateInterval.contains includes the end. Use half-open local days.
        guard !item.missing, item.status.countsAsWork else { return nil }
        if item.status == .done {
            guard let date = item.completed, date >= day.start, date < day.end else { return nil }
            return .completed
        }
        if let due = item.due {
            if PlanDeadline.hasPassed(item, at: now) { return .overdue }
            if due < day.end { return .dueToday }
        }
        if let parts = item.scheduleParts {
            return parts.contains(where: { $0.displayDay(in: PlanPolicy.calendar) == day.start }) ? .planned : nil
        }
        let planned = item.origin == .omniFocus ? schedule?.day : item.planned
        guard let local = planned, local >= day.start, local < day.end else { return nil }
        return .planned
    }

    private let entries: [Entry]
    private let hierarchy: PlannerListHierarchy
    let folders: OmniFolderIndex
    private let projects: Choices
    private let tags: Choices
    private let workScoped: Bool
    private let allowsInbox: Bool

    init(catalog: OmniCatalog, items: [PlanItem], workScope: PlanWorkScope = .init()) throws {
        try Task.checkCancellation()
        try catalog.validate(items: items)
        let work = try workScope.resolve(catalog: catalog)
        folders = try OmniFolderIndex(catalog: catalog, work: work)
        workScoped = work.active
        allowsInbox = work.allowsProject(nil)
        var positions = [String: Int](), ids = Set<UUID>()
        for (offset, item) in items.enumerated() where item.origin == .omniFocus && !item.missing {
            try Task.checkCancellation()
            try item.validate()
            guard let id = item.remoteID, ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            // The validated catalog disallows cross-project parent edges.
            // Select entire project trees before search, grouping or totals.
            if item.status.countsAsWork && work.includes(item) { positions[id] = offset }
        }

        let schedules = try OmniPlanSchedules(validated: catalog, items: items)
        // Catalog validation has bounded parent chains and excluded cycles.
        // Preserve relationships even if relatives fall outside today's filter.
        var parents = [String: String]()
        for id in positions.keys {
            try Task.checkCancellation()
            var parent = catalog.parents[id]
            while let key = parent, positions[key] == nil { parent = catalog.parents[key] }
            parents[id] = parent
        }
        let groups = Set(parents.values)
        let restrictions = WeekBaseline.Groups(items: items, catalog: catalog)
        var legacyTags = [PlanFacet](), legacyPaths = [String: [String]]()
        var rows = try catalog.taskIDs.compactMap { id -> Entry? in
            try Task.checkCancellation()
            guard let offset = positions[id] else { return nil }
            // Legacy snapshots have no tag directory. Preserve the first
            // occurrence in catalog order, even for identical display paths.
            if catalog.tags == nil {
                for tag in items[offset].tags {
                    if let path = legacyPaths[tag.id] {
                        guard path == tag.path else { throw PlanArchivePolicy.invalidSync }
                    } else {
                        guard legacyTags.count < OmniCatalog.maxTags else { throw PlanArchivePolicy.invalidSync }
                        legacyPaths[tag.id] = tag.path
                        legacyTags.append(tag)
                    }
                }
            }
            let title = parents[id].flatMap { positions[$0] }.map { items[$0].title }
            let item = items[offset]
            return Entry(item: item, project: item.project, parentTitle: title,
                         hasChildren: groups.contains(id), schedule: schedules[item],
                         canInspect: restrictions.includes(item) && restrictions.canInspect(item))
        }
        projects = try Choices(folders.projects)
        tags = try Choices(catalog.tags ?? legacyTags)
        // A customer only owns tasks linked by an exact live project ID.
        // Never infer membership from a stored path or a matching title.
        let directory = Dictionary(uniqueKeysWithValues: folders.projects.map { ($0.id, $0) })
        let localParents = Set(items.lazy.filter {
            $0.origin == .local && !$0.missing && $0.status.countsAsWork && work.includes($0)
        }.compactMap(\.localParentID))
        for item in items where item.origin != .omniFocus {
            try Task.checkCancellation()
            guard let id = item.project?.id, let project = directory[id] else { continue }
            try item.validate()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            let plan = item.planned.map { OmniPlanSchedule.own(day: $0, external: nil, instant: nil) }
            rows.append(Entry(item: item, project: project, parentTitle: nil,
                              hasChildren: localParents.contains(item.id), schedule: plan))
        }
        if localParents.isEmpty && catalog.parents.isEmpty {
            hierarchy = .empty
        } else {
            let eligible = try rows.compactMap { entry -> PlanItem? in
                try Task.checkCancellation()
                let item = entry.item
                return !item.missing && item.status.countsAsWork ? item : nil
            }
            let tree = try PlannerListHierarchy(items: eligible, catalog: catalog)
            hierarchy = tree
            // Today, resume and reports search the same direct parent. Resolve
            // local links only after validating both endpoints in this directory.
            if !localParents.isEmpty {
                for index in rows.indices where rows[index].item.origin == .local {
                    try Task.checkCancellation()
                    let id = rows[index].item.id
                    rows[index].parentTitle = tree.parentTitle(of: id)
                }
            }
        }
        entries = rows
    }

    private func selection(for filter: Filter, reportFolders: Set<String>?) throws -> Selection {
        try Task.checkCancellation()
        try WorkWeek.validateFolders(reportFolders, filter: filter)
        try PlanPolicy.checkInput(filter.query, Policy.query, limit: PlannerLayout.filterLimit)
        let scoped: Choices
        let folderLabel: String?
        let owners = try reportFolders.map { try folders.reportOwners(in: $0) }
        if let owners {
            scoped = try Choices(restricting: projects, to: Set(owners.keys))
            folderLabel = nil
        } else if let id = filter.folderID {
            let ids = try folders.projectIDs(in: id)
            folderLabel = folders.label(for: id)
            scoped = try Choices(restricting: projects, to: ids ?? [])
        } else {
            scoped = projects
            folderLabel = nil
        }
        return try Self.makeSelection(filter: filter, scoped: scoped, tags: tags, workScoped: workScoped,
                                      allowsInbox: allowsInbox, folderLabel: folderLabel, owners: owners)
    }

    private static func makeSelection(filter: Filter, scoped: Choices, tags: Choices,
                                      workScoped: Bool, allowsInbox: Bool, folderLabel: String? = nil,
                                      owners: [String: String]? = nil) throws -> Selection {
        let folderUnavailable = filter.folderID != nil && folderLabel == nil
        var projectUnavailable = false, tagUnavailable = false
        switch filter.project {
        case .all: break
        case .inbox: projectUnavailable = filter.folderID != nil || !allowsInbox
        case .project(let id): projectUnavailable = try scoped.unavailable(id)
        }
        if case .tag(let id) = filter.tag { tagUnavailable = try tags.unavailable(id) }

        let term = filter.query.clean
        return try Selection(projectChoices: scoped, tagChoices: tags, folderLabel: folderLabel,
                             folderUnavailable: folderUnavailable, projectUnavailable: projectUnavailable,
                             tagUnavailable: tagUnavailable, workScoped: workScoped,
                             allowsInbox: allowsInbox && filter.folderID == nil && owners == nil,
                             reportOwners: owners, filter: filter, term: term,
                             foundProjects: scoped.matching(term), foundTags: tags.matching(term),
                             includeInbox: Policy.inbox.localizedCaseInsensitiveContains(term))
    }

    /// The last work can predate today. Use the exact list selection before
    /// day grouping, including its directory, source and parent-title checks.
    private static func resumableIDs(in rows: [Entry], selection: Selection,
                                     customer: Bool) throws -> Set<UUID> {
        guard !selection.unavailable else { throw OmniFolderIndex.unavailable }
        var result = Set<UUID>()
        for row in rows {
            try Task.checkCancellation()
            guard row.canInspect, row.item.isUnfinished, !row.item.missing,
                  !customer || selection.includesSource(row.item),
                  selection.matches(row.item, parentTitle: row.parentTitle) else { continue }
            result.insert(row.item.id)
        }
        return result
    }

    func resumableIDs(filter: Filter) throws -> Set<UUID> {
        guard filter.folderID != nil else { throw OmniFolderIndex.unavailable }
        return try Self.resumableIDs(in: entries, selection: selection(for: filter, reportFolders: nil),
                                     customer: true)
    }

    /// The weekly report needs completed, scheduled and overdue records from
    /// the same snapshot. No day grouping or inherited plan becomes an input.
    func visitReportItems(filter: Filter, reportFolders: Set<String>? = nil,
                          _ visit: (PlanItem) -> Void) throws -> Selection {
        try visitReportRows(filter: filter, reportFolders: reportFolders) { item, _ in
            visit(item)
        }
    }

    func visitReportRows(filter: Filter, reportFolders: Set<String>? = nil,
                         _ visit: (PlanItem, Bool) -> Void) throws -> Selection {
        let selection = try selection(for: filter, reportFolders: reportFolders)
        guard !selection.unavailable else { throw OmniFolderIndex.unavailable }
        for entry in entries {
            try Task.checkCancellation()
            var item = entry.item
            guard !item.missing, item.status.countsAsWork, selection.includesSource(item),
                  selection.matches(item, parentTitle: entry.parentTitle) else { continue }
            item.project = entry.project
            visit(item, entry.hasChildren)
        }
        return selection
    }

    func page(now: Date, filter: Filter = .init(), reportFolders: Set<String>? = nil) throws -> Page {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        let selection = try selection(for: filter, reportFolders: reportFolders)
        let day = PlanFilter(scope: .day, focus: now).interval
        guard day.end > now else { throw PlanPolicy.invalid }
        var groups = [Group: [Row]](), next = day.end
        var authorized = Set<UUID>()
        for entry in entries {
            try Task.checkCancellation()
            let item = entry.item
            guard selection.includesSource(item), !item.missing, item.status.countsAsWork else { continue }
            let permitted = selection.permits(item)
            if permitted && !hierarchy.isEmpty { authorized.insert(item.id) }
            guard let group = Self.group(for: item, schedule: entry.schedule, at: now, day: day) else { continue }
            if group == .dueToday, let due = item.due, !PlanDeadline.isDateOnly(item) {
                next = min(next, due.addingTimeInterval(Self.afterDeadline))
            }
            guard permitted, selection.matchesQuery(item, parentTitle: entry.parentTitle) else { continue }
            groups[group, default: []].append(entry.row(in: group, day: day))
        }
        // Stable sort retains catalog order when timestamps tie or are absent.
        for group in Group.allCases {
            try Task.checkCancellation()
            groups[group]?.sort(by: Row.earlier)
        }
        return Page(groups: groups, selection: selection, nextRefresh: next,
                    hierarchy: hierarchy.restricting(to: authorized))
    }
}

extension OmniTodayIndex {
    /// The personal list can include local-only projects and unassigned tasks.
    /// It is deliberately not an OmniTodayIndex: a mixed snapshot must never
    /// become input to the folder/owner-based work-report APIs.
    struct Personal: Sendable {
        private let rows: [Entry]
        private let projects: Choices
        private let tags: Choices
        private let workScoped: Bool
        private let allowsInbox: Bool
        private let catalog: OmniCatalog?
        private let capacity: PlanCapacitySettings
        private let hierarchy: PlannerListHierarchy

        init(items: [PlanItem], catalog: OmniCatalog?, enabled: Bool, preferences: PlanPreferences,
             origin: PlanOrigin?) throws {
            try Task.checkCancellation()
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            try preferences.validate()
            let directory = enabled ? catalog : nil
            self.catalog = directory
            capacity = preferences.effectiveCapacity
            try directory?.validate(items: items)
            let work = try preferences.workScope.resolve(catalog: directory)
            guard !work.unavailable else { throw PlanWorkScope.unavailable }
            workScoped = work.active
            allowsInbox = work.allowsProject(nil)
            let inherited = try directory.map { try OmniPlanSchedules(validated: $0, items: items) }
            let restrictions = WeekBaseline.Groups(items: items, catalog: directory)
            var ids = Set<UUID>(), executions = Set<UUID>()
            var visible = [PlanItem]()
            var local = [UUID: String](), remote = [String: String]()
            var localParents = Set<UUID>()
            let remoteParents = Set(directory?.parents.values.map { $0 } ?? [])
            for item in items {
                try Task.checkCancellation()
                guard ids.insert(item.id).inserted, executions.insert(item.reviewIdentity).inserted
                else { throw PlanArchivePolicy.invalidSync }
                guard !item.missing, item.status.countsAsWork, work.includes(item),
                      origin == nil || origin == item.origin else { continue }
                if item.origin == .omniFocus {
                    guard directory != nil, let key = item.remoteID, restrictions.includes(item) else { continue }
                    remote[key] = item.title
                } else {
                    local[item.id] = item.title
                    if let parent = item.localParentID { localParents.insert(parent) }
                }
                try item.validate()
                visible.append(item)
            }
            try PlanWorkLog.validate(visible)
            if localParents.isEmpty && remoteParents.isEmpty {
                hierarchy = .empty
            } else {
                hierarchy = try PlannerListHierarchy(items: visible, catalog: directory)
            }
            let current = try directory?.projectFacets().filter { work.allowsProject($0.id) } ?? []
            let projectOptions = PlanWorkflow.facets(visible, group: .project, catalogProjects: current)
            let tagOptions = PlanWorkflow.facets(visible, group: .tag, catalogTags: directory?.tags ?? [])
            projects = try Choices(projectOptions, source: .todayProjects)
            tags = try Choices(tagOptions, source: .todayTags)
            let names = Dictionary(uniqueKeysWithValues: projectOptions.map { ($0.id, $0) })
            rows = try visible.map { item in
                try Task.checkCancellation()
                var schedule = inherited?[item]
                if let day = item.planned, let clock = item.plannedClock {
                    schedule = .own(day: day, external: day, instant: clock.exactDate(on: day))
                } else if item.origin != .omniFocus, let day = item.planned {
                    schedule = .own(day: day, external: nil, instant: nil)
                }
                let parent = item.remoteID.flatMap { directory?.parents[$0] }.flatMap { remote[$0] }
                    ?? item.localParentID.flatMap { local[$0] }
                let hasChildren = item.remoteID.map { remoteParents.contains($0) } ?? localParents.contains(item.id)
                return Entry(item: item, project: item.project.flatMap { names[$0.id] }, parentTitle: parent,
                             hasChildren: hasChildren, schedule: schedule, canInspect: restrictions.canInspect(item))
            }
        }

        private func selection(for filter: Filter) throws -> Selection {
            try Task.checkCancellation()
            try PlanPolicy.checkInput(filter.query, Policy.query, limit: PlannerLayout.filterLimit)
            guard filter.folderID == nil, filter.sources == .omni else { throw OmniFolderIndex.unavailable }
            return try OmniTodayIndex.makeSelection(filter: filter, scoped: projects, tags: tags,
                                                     workScoped: workScoped, allowsInbox: allowsInbox)
        }

        func resumableIDs(filter: Filter) throws -> Set<UUID> {
            // Personal rows already apply the active source in the initializer.
            try OmniTodayIndex.resumableIDs(in: rows, selection: selection(for: filter), customer: false)
        }

        /// Search the same authorized snapshot before grouping by date so a task
        /// without a plan can be picked. The scheduler still checks the complete
        /// graph, available minutes and write access for the selected interval.
        func schedulingItems(filter: Filter = .init()) throws -> [PlanItem] {
            let selection = try selection(for: filter)
            guard !selection.unavailable else { throw OmniFolderIndex.unavailable }
            return try rows.compactMap { entry in
                try Task.checkCancellation()
                guard entry.canInspect, !entry.hasChildren, entry.item.isUnfinished,
                      entry.schedule?.inherited != true, entry.item.schedulePinned != true,
                      selection.matches(entry.item, parentTitle: entry.parentTitle) else { return nil }
                return entry.item
            }
        }

        func page(now: Date, filter: Filter = .init()) throws -> Page {
            try PlanPolicy.validateDate(now)
            let selection = try selection(for: filter)
            let period = TaskBoardPeriod(focus: now)
            try period.validate()
            let day = period.interval
            var groups = [Group: [Row]](), next = day.end
            var authorized = Set<UUID>()
            var seconds = Int.zero
            for entry in rows {
                try Task.checkCancellation()
                let item = entry.item
                // Source and work visibility have already been applied to personal rows.
                guard selection.permits(item) else { continue }
                if !hierarchy.isEmpty { authorized.insert(item.id) }
                guard selection.matchesQuery(item, parentTitle: entry.parentTitle) else { continue }
                let execution = PlanExecution(item, at: now, catalog: catalog, settings: capacity)
                if let change = execution.nextChange, change > now { next = min(next, change) }
                let todaySeconds = period.actualSeconds(for: item, now: now)
                seconds += todaySeconds
                if let completed = item.completed, completed > now {
                    next = min(next, completed)
                    continue
                }
                guard let group = group(entry, execution: execution.status, workedToday: todaySeconds > .zero,
                                        now: now, day: day) else { continue }
                if group == .dueToday, let due = item.due, !PlanDeadline.isDateOnly(item) {
                    next = min(next, due.addingTimeInterval(OmniTodayIndex.afterDeadline))
                }
                var row = entry.row(in: group, day: day)
                row.running = execution.status == .doing
                row.phase = execution.phase
                // A task can stay in progress or completed all day while the
                // time link must advance to its next visible reservation.
                if execution.phase == .doing || execution.phase == .done, let parts = item.scheduleParts {
                    var currentEnd: Date?
                    for part in parts where part.day == day.start && part.uses(.current) {
                        if let currentEnd {
                            next = min(next, currentEnd)
                            break
                        }
                        if let interval = try? part.interval(), interval.end > now { currentEnd = interval.end }
                    }
                }
                row.todaySeconds = todaySeconds
                groups[group, default: []].append(row)
            }
            for group in Group.allCases {
                try Task.checkCancellation()
                groups[group]?.sort(by: Row.earlier)
            }
            return Page(groups: groups, selection: selection, nextRefresh: next,
                        hierarchy: hierarchy.restricting(to: authorized), personalSeconds: seconds)
        }

        private func group(_ entry: Entry, execution: PlanStatus, workedToday: Bool,
                           now: Date, day: DateInterval) -> Group? {
            let item = entry.item
            if item.status == .done {
                return OmniTodayIndex.group(for: item, schedule: entry.schedule, at: now, day: day)
            }
            if PlanDeadline.hasPassed(item, at: now) { return .overdue }
            if let due = item.due, due < day.end { return .dueToday }
            var planned = OmniTodayIndex.group(for: item, schedule: entry.schedule, at: now, day: day) == .planned
            var last = item.scheduleParts == nil ? item.lastScheduledDay ?? entry.schedule?.day
                : item.scheduleParts?.last?.displayDay(in: PlanPolicy.calendar)
            // An explicit civil-day duration occupies every covered day. An
            // estimate alone must not extend the reservation into tomorrow.
            if item.scheduleParts == nil, let duration = item.durationDays,
               duration > PlanCapacitySettings.durationDaysRange.lowerBound, let start = last,
               let span = GanttScheduleSpan.resolve(for: item, planned: start, catalog: catalog, settings: capacity) {
                planned = span.covers(day: day.start)
                last = span.estimatedEnd
            }
            // A future part already covers the next session. An earlier
            // reservation or yesterday's work alone must not bring it back.
            if !planned, !workedToday, let last, last >= day.end { return nil }
            if execution == .doing { return .running }
            if planned { return .planned }
            if let last, last < day.start { return .carryover }
            return nil
        }
    }
}
