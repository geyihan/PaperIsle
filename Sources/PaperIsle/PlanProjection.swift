import Foundation
import OSLog
import IsleCore

extension PlanItem {
    var isUnfinished: Bool { !missing && (status == .todo || status == .doing) }

    /// Display only. Keep identity, persisted status and edit tokens unchanged.
    func displayedStatus(running: Bool) -> PlanStatus {
        running && !missing && status == .todo ? .doing : status
    }
}

extension TaskBoardSortPreset {
    /// Only resolve expensive dates and project paths for the selected rule.
    /// A segmented reservation uses the first part on the displayed day.
    func listKey(_ item: PlanItem, schedule: OmniPlanSchedule?, due: Date?, catalog: OmniCatalog?,
                 labels: PlanProjectLabels, day: Date? = nil) -> Key {
        func plannedStart() -> Date? {
            if let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount,
               let part = parts.first(where: { day == nil || $0.day == day }) {
                guard part.uses(PlanPolicy.calendar.timeZone) else { return part.day }
                return (try? part.interval().start) ?? part.day
            }
            guard let date = item.planned else { return schedule?.time ?? schedule?.day }
            let clock = DayTimelineLayout.resolvedClock(for: item, on: date, catalog: catalog)
            return clock?.exactDate(on: date) ?? date
        }
        let estimate = self == .estimate || self == .longest
            ? PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) : nil
        return Key(title: item.title, planned: self == .planned ? plannedStart() : nil,
                   deadline: due, estimate: estimate,
                   project: self == .project ? item.project.map { labels.fullLabel(for: $0) } : nil)
    }
}

struct PlanStats: Equatable, Sendable {
    private(set) var total = 0, finished = 0, extras = 0, onTime = 0, postponed = 0, running = 0
    private(set) var unknownTime = 0, cancelled = 0, missing = 0, unplanned = 0
    private(set) var delayed = 0
    var late: Int { finished - unknownTime - onTime }
    var waiting: Int { total - finished - running }
    var hasReportRows: Bool { total + unplanned + cancelled > .zero }
    var fraction: Double { total == .zero ? .zero : Double(finished) / Double(total) }
    var rate: String { Self.rate(finished: finished, total: total) }
    static func rate(finished: Int, total: Int) -> String {
        guard total > .zero else { return PlanCalendarLayout.valueMissing }
        return "\(Int((Double(finished) / Double(total) * Double(PlanPolicy.percent)).rounded()))%"
    }

    init(_ items: [PlanItem] = [], runningIDs: Set<UUID> = []) {
        let calendar = PlanPolicy.calendar
        for item in items {
            if item.missing { missing += 1; continue }
            guard item.status.countsAsWork else { cancelled += 1; continue }
            // The report retains every change to an existing schedule.
            // Only a move to a later local calendar day is a delay.
            for move in item.moves {
                guard let from = move.from else { continue }
                postponed += 1
                if let to = move.to, calendar.compare(to, to: from, toGranularity: .day) == .orderedDescending {
                    delayed += 1
                }
            }
            if item.extra {
                unplanned += 1
                if item.status == .done { extras += 1 }
                continue
            }
            total += 1
            if item.displayedStatus(running: runningIDs.contains(item.id)) == .doing { running += 1 }
            guard item.status == .done else { continue }
            finished += 1
            guard let goal = item.completionTarget, let actual = item.completed else {
                unknownTime += 1
                continue
            }
            if calendar.compare(actual, to: goal, toGranularity: .day) != .orderedDescending { onTime += 1 }
        }
    }
}

struct PlanDay: Identifiable, Sendable {
    let date: Date
    let items: [PlanItem]
    let stats: PlanStats
    let outline: PlanCalendarOutline
    var id: Date { date }
    init(date: Date, items: [PlanItem], outline: PlanCalendarOutline? = nil, runningIDs: Set<UUID> = []) {
        self.outline = outline ?? PlanCalendarOutline(flat: items)
        self.date = date
        self.items = items
        stats = PlanStats(items, runningIDs: runningIDs)
    }

    /// Several civil days may share a task. Keep first display order for
    /// keyboard navigation, report counts and totals.
    static func uniqueItems(in days: [PlanDay]) -> [PlanItem] {
        var ids = Set<UUID>()
        return days.flatMap { $0.items.filter { ids.insert($0.id).inserted } }
    }

    /// A display filter narrows the cards while the progress bar still describes the full day.
    init(filtering day: Self, by include: (PlanItem) -> Bool) throws {
        try Task.checkCancellation()
        date = day.date
        items = day.items.filter(include)
        outline = try PlanCalendarOutline(filtering: day.outline, by: include)
        stats = day.stats
    }

    /// Reorder a finished display projection. Keep the original assignment set
    /// and daily totals, even when the outline carries inherited context.
    init(sorting day: Self, by preset: TaskBoardSortPreset, projection: PlanProjection,
         catalog: OmniCatalog?) throws {
        date = day.date
        stats = day.stats
        let sorted = try PlanCalendarOutline(sorting: day.outline, by: preset) { row in
            preset.listKey(row.item, schedule: row.schedule, due: projection.effectiveDues[row.id] ?? row.item.due,
                           catalog: catalog, labels: projection.projectLabels, day: day.date)
        }
        outline = sorted
        items = sorted.rows.compactMap { $0.isContext ? nil : $0.item }
        guard items.count == day.items.count else { throw PlanArchivePolicy.invalidSync }
    }
}

struct PlanFilter: Hashable, Sendable {
    var scope: PlanScope = .week
    var focus = PlanPolicy.calendar.startOfDay(for: .now)
    var source: PlanOrigin?
    var selected = Set<String>()
    var reviewDay = false
    var showCancelled = false
    var hideUnavailable = false
    var customer: OmniCustomerScope? = nil

    var isDailyReview: Bool { scope == .review && reviewDay }
    var includesCancelled: Bool { scope == .review || showCancelled }

    /// Both calendar and timeline keep a stale selection restrictive. Hiding
    /// a tag explicitly removes that tag from the active selection.
    func validatedSelection(preferences: PlanPreferences) throws -> Set<String> {
        try preferences.validate()
        try PlanPolicy.validateDate(focus)
        guard selected.count <= PlanPolicy.maxItems * PlanPolicy.maxTags,
              selected.allSatisfy({ $0 == PlanProjection.unassigned || TaskLinkPolicy.validID($0) }) else {
            throw PlanPolicy.invalid
        }
        return preferences.group == .tag ? selected.subtracting(preferences.hidden) : selected
    }

    func customerResolution(in catalog: OmniCatalog?,
                            work: PlanWorkScope.Resolution? = nil) throws -> OmniFolderIndex.Resolution? {
        if work?.unavailable == true { throw PlanWorkScope.unavailable }
        guard let customer else { return nil }
        guard source == nil || source == customer.sources.planOrigin, let catalog,
              let scope = try OmniFolderIndex(catalog: catalog, work: work).resolve(customer) else {
            PlanArchivePolicy.log.error("Plan customer scope unavailable")
            throw OmniFolderIndex.unavailable
        }
        return scope
    }

    mutating func selectDay(_ date: Date) {
        guard (PlanPolicy.earliest...PlanPolicy.latest).contains(date) else { return }
        focus = date
        if scope == .review { reviewDay = true }
        else { scope = .day }
    }

    /// The store has already checked this snapshot during the save/refresh.
    /// Month cells only show independently scheduled tasks.
    mutating func revealSchedule(of item: PlanItem, catalog: OmniCatalog?, items: [PlanItem]) {
        selected.removeAll()
        if source != item.origin { source = nil }
        var day = item.planned
        if day == nil, let catalog, let id = item.remoteID, catalog.parents[id] != nil {
            do {
                let schedules = try OmniPlanSchedules(validated: catalog, items: items)
                day = schedules[item]?.day
            } catch {
                PlanArchivePolicy.log.error("Could not resolve saved task schedule")
                return
            }
        }
        focusSchedule(day, inherited: item.planned == nil)
    }

    mutating func focusSchedule(_ day: Date?, inherited: Bool) {
        guard let day else { scope = .unscheduled; return }
        focus = day
        if scope == .unscheduled || scope == .review || (scope == .month && inherited) { scope = .week }
    }

    var unit: Calendar.Component {
        switch scope {
        case .day, .unscheduled: .day
        case .week: .weekOfYear
        case .review: isDailyReview ? .day : .weekOfYear
        case .month: .month
        }
    }
    var interval: DateInterval {
        let cal = PlanPolicy.calendar
        return cal.dateInterval(of: unit, for: focus) ?? DateInterval(start: focus, duration: .zero)
    }
    var dates: [Date] {
        let cal = PlanPolicy.calendar, span = interval
        var start = span.start, end = span.end
        if scope == .month {
            start = cal.dateInterval(of: .weekOfYear, for: span.start)?.start ?? start
            if let last = cal.date(byAdding: .day, value: -1, to: span.end) {
                end = cal.dateInterval(of: .weekOfYear, for: last)?.end ?? end
            }
        }
        let count = cal.dateComponents([.day], from: start, to: end).day ?? .zero
        return (0..<min(PlanPolicy.maxGrid, max(1, count))).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }
    func shifting(_ steps: Int) -> Date? {
        guard let date = PlanPolicy.calendar.date(byAdding: unit, value: steps, to: focus),
              (PlanPolicy.earliest...PlanPolicy.latest).contains(date) else { return nil }
        return date
    }
    var title: String {
        let cal = PlanPolicy.calendar
        func display(_ date: Date, year: Bool, month: Bool = true) -> String {
            (year ? "\(cal.component(.year, from: date)) 年 " : "") +
                (month ? "\(cal.component(.month, from: date)) 月 " : "") +
                "\(cal.component(.day, from: date)) 日"
        }
        switch scope {
        case .unscheduled: return scope.rawValue
        case .month: return "\(cal.component(.year, from: focus)) 年 \(cal.component(.month, from: focus)) 月"
        case .day: return display(focus, year: true)
        case .week, .review:
            if isDailyReview { return display(focus, year: true) }
            let first = interval.start
            guard let last = cal.date(byAdding: .day, value: -1, to: interval.end) else { return display(focus, year: true) }
            let cross = !cal.isDate(first, equalTo: last, toGranularity: .year)
            let sameMonth = cal.isDate(first, equalTo: last, toGranularity: .month)
            return display(first, year: cross || !cal.isDate(first, equalTo: .now, toGranularity: .year)) +
                " – " + display(last, year: cross, month: !sameMonth)
        }
    }
}

struct PlanBucket: Identifiable, Sendable {
    let id: String
    let label: String
    let path: String
    var count: Int
    var pinned = false
    // The chooser can distinguish identical paths without changing report text.
    var pathHint: String?
    var displayPath: String { pathHint ?? path }
}

/// A collapsed top-level tag represents a union of its descendants. IDs of
/// actual OmniFocus items always stay intact, including after a rename.
struct PlanTagTree: Sendable {
    struct Root: Identifiable, Sendable {
        let id: String
        let label: String
        let children: [PlanFacet]
    }
    let tags: [PlanFacet]
    let branches: [Root]
    let parent: [String: String]
    static let treePrefix = "tree_"

    /// A tag has no folder membership of its own. Only in-scope tasks
    /// can supply a tag when a work or customer restriction is active.
    static func directory(for items: [PlanItem], catalog: OmniCatalog?,
                          customer: OmniFolderIndex.Resolution?, work: PlanWorkScope.Resolution) throws -> [PlanFacet] {
        if let customer { return try customer.currentTags(in: catalog, for: items) }
        let tags = catalog?.tags ?? []
        _ = try OmniCatalog.tagPaths(tags)
        guard work.active, !tags.isEmpty else { return tags }
        var present = Set<String>()
        for item in items {
            try Task.checkCancellation()
            present.formUnion(item.tags.lazy.map(\.id))
        }
        return tags.filter { present.contains($0.id) }
    }

    /// Use the same grouping for post-save reveal and collapsed Gantt tags.
    static func scoped(_ items: [PlanItem], catalog: OmniCatalog?, customer: OmniFolderIndex.Resolution?,
                       work: PlanWorkScope.Resolution) throws -> Self {
        let visible = try items.filter { item in
            try Task.checkCancellation()
            return !item.missing && work.includes(item) && (customer?.includes(item) ?? true)
        }
        let tags = try directory(for: visible, catalog: catalog, customer: customer, work: work)
        return Self(visible, catalogTags: tags)
    }

    init(_ items: [PlanItem], catalogTags: [PlanFacet] = []) {
        tags = PlanWorkflow.facets(items, group: .tag, catalogTags: catalogTags)
        let roots = Dictionary(grouping: tags, by: { $0.path.first ?? $0.name })
        var rows = [Root](), parents = [String: String]()
        for (name, nodes) in roots where nodes.contains(where: { $0.path.count > 1 }) {
            guard let rootID = try? PlanFacet.local(name).id else { continue }
            let id = Self.treePrefix + rootID
            rows.append(Root(id: id, label: name, children: nodes))
            for tag in nodes { parents[tag.id] = id }
        }
        parent = parents
        branches = rows.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
}

struct PlanProjection: Sendable {
    static let unassigned = ".none"
    let days: [PlanDay]
    let buckets: [PlanBucket]
    /// The chooser includes unused tags even when empty shortcuts are hidden.
    let chooserBuckets: [PlanBucket]
    let projectLabels: PlanProjectLabels
    let stats: PlanStats
    let count: Int
    /// Number that the current selection can reveal, counting each task once.
    let hiddenCancelled: Int
    let hiddenUnavailable: Int
    let includesCancelled: Bool
    let tree: PlanTagTree
    let selected: Set<String>
    let rows: [PlanItem]
    let timeIndex: PlanTimeIndex
    let dayCapacities: [Date: DayCapacitySummary]
    let availabilities: [UUID: PlanAvailability]
    let needsOmniMetaRefresh: Bool
    let customer: OmniCustomerScope?
    let customerLabel: String?
    let workScope: PlanWorkScope.Resolution
    let workNeedsCatalog: Bool
    let runningIDs: Set<UUID>
    let executionPhases: [UUID: PlanExecution.Phase]
    let nextExecutionChange: Date?
    /// The validated semantic source used by this calendar projection.
    let derived: PlanDerivedSnapshot
    let effectiveDues: [UUID: Date]

    /// The Gantt chart and the calendar's post-save reveal must respect the
    /// same collapsed tag branches and unassigned buckets.
    static func matchesGroup(_ item: PlanItem, preferences: PlanPreferences, selected: Set<String>,
                             tagParents: [String: String]) -> Bool {
        guard !item.missing else { return false }
        if selected.isEmpty { return true }
        switch preferences.group {
        case .project:
            return selected.contains(item.project?.id ?? unassigned)
        case .library:
            let keys = item.documentKeys
            return keys.isEmpty ? selected.contains(unassigned) : keys.contains { selected.contains($0.library.uuidString) }
        case .tag:
            if item.tags.isEmpty { return selected.contains(unassigned) }
            return item.tags.contains { tag in
                guard !preferences.hidden.contains(tag.id) else { return false }
                if let parent = tagParents[tag.id], preferences.collapsed.contains(parent) {
                    return selected.contains(parent)
                }
                return selected.contains(tag.id)
            }
        }
    }

    static func make(items snapshot: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
                     libraries: [UUID: String] = [:], catalog: OmniCatalog? = nil,
                     projectDisplay: PlanProjectDisplay = .automatic,
                     dependencies: [PlanDependency] = [],
                     busy: [CalendarBusySpan] = [], now: Date = .now,
                     derivedSnapshot: PlanDerivedSnapshot? = nil) throws -> Self {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        let selected = try filter.validatedSelection(preferences: preferences)
        guard snapshot.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let showsPlanTime = filter.scope == .day || filter.scope == .week
        let externalTree = (catalog?.parents.isEmpty == false || (showsPlanTime && catalog?.plannedDates?.isEmpty == false)) &&
            (filter.source == nil || filter.source == .omniFocus)
        let localTree = (filter.source == nil || filter.source == .local) && snapshot.contains { $0.localParentID != nil }
        let useHierarchy = filter.scope != .month && (externalTree || localTree)
        let work = try preferences.workScope.resolve(catalog: catalog)
        let derivedInput: [PlanItem]
        if derivedSnapshot != nil {
            derivedInput = snapshot
        } else {
            // Keep the legacy read-only projection boundary for an unscoped
            // malformed archive. Report writing performs the final rejection.
            var seenDerived = Set<UUID>()
            derivedInput = snapshot.filter { seenDerived.insert($0.id).inserted }
        }
        let derived = try derivedSnapshot ?? PlanDerivedSnapshot(
            items: derivedInput, catalog: catalog, preferences: preferences,
            dependencies: dependencies, now: now
        )
        let customer = try filter.customerResolution(in: catalog, work: work)
        // Validate the entire directory before reducing it. The hierarchy
        // below still needs every row to verify parent links and schedules.
        let restricted = work.active || customer != nil
        if restricted && !useHierarchy { try catalog?.validate(items: snapshot) }
        var seen = Set<UUID>()
        let items = try snapshot.filter { item in
            try Task.checkCancellation()
            if restricted {
                guard seen.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
                if work.active || (customer?.sources == .all && item.origin != .omniFocus) { try item.validate() }
            }
            return !item.missing && work.includes(item) && (customer?.includes(item) ?? true)
        }
        let catalogTags = try PlanTagTree.directory(for: items, catalog: catalog, customer: customer, work: work)
        if let customer {
            PlanArchivePolicy.log.debug("Calendar customer scope resolved, tasks=\(items.count), projects=\(customer.projectIDs.count)")
        }
        if work.active { PlanArchivePolicy.log.debug("Calendar work scope resolved, tasks=\(items.count)") }
        let tree = PlanTagTree(items, catalogTags: catalogTags)
        try Task.checkCancellation()
        let cal = PlanPolicy.calendar
        let span = filter.interval
        let grouping = preferences.group
        let projectLabels: PlanProjectLabels
        var projects = [String: PlanFacet]()
        if grouping == .project {
            // Use the same project set across dates, including unscheduled children.
            for item in items {
                try Task.checkCancellation()
                if let project = item.project { projects[project.id] = project }
            }
            if filter.customer?.sources == .all, let catalog {
                for facet in try catalog.projectFacets() where projects[facet.id] != nil {
                    projects[facet.id] = facet
                }
            }
            projectLabels = try PlanProjectLabels(projects: Array(projects.values), display: projectDisplay)
        } else {
            projectLabels = PlanProjectLabels()
        }
        let pins = Dictionary(uniqueKeysWithValues: preferences.pinned.enumerated().map { ($0.element, $0.offset) })
        var choices = [String: PlanBucket]()
        var hiddenCancelled = Int.zero
        var hiddenUnavailable = Int.zero
        var results = [(item: PlanItem, dates: [Date], keys: Set<String>)]()
        let timeIndex = PlanTimeIndex(items: snapshot, catalog: catalog, dependencies: dependencies)
        let projectStatuses = timeIndex.statuses
        let blockedByDep = timeIndex.blocked
        let referenceToday = cal.startOfDay(for: now)
        let unassigned = PlanBucket(id: unassigned, label: grouping.unassigned, path: grouping.unassigned, count: .zero)

        // Establish the visible directory independently from the tasks in the
        // date range. The same bucket ID is then used for selection and counting.
        var tagGroups = [String: String]()
        if grouping == .tag {
            var scoped = Set<String>()
            if let source = filter.source {
                if source == .omniFocus { scoped.formUnion(catalogTags.lazy.map(\.id)) }
                for item in items where item.origin == source {
                    scoped.formUnion(item.tags.lazy.map(\.id))
                }
            }
            for tag in tree.tags where !preferences.hidden.contains(tag.id) {
                try Task.checkCancellation()
                guard filter.source == nil || scoped.contains(tag.id) else { continue }
                if let branch = tree.parent[tag.id], preferences.collapsed.contains(branch) {
                    let label = tag.path.first ?? tag.name
                    tagGroups[tag.id] = branch
                    choices[branch] = .init(id: branch, label: label, path: label + "（含子标签）", count: .zero)
                } else {
                    tagGroups[tag.id] = tag.id
                    choices[tag.id] = .init(id: tag.id, label: tag.name, path: tag.fullName,
                                            count: .zero, pinned: pins[tag.id] != nil)
                }
            }
            PlanArchivePolicy.log.debug("Plan tags: catalog=\(catalogTags.count), merged=\(tree.tags.count), groups=\(choices.count)")
        }

        func keys(_ item: PlanItem, count: Bool) -> Set<String> {
            var values = Set<String>()
            func insert(_ entry: PlanBucket) {
                guard count || !preferences.hideEmpty || selected.contains(entry.id) else { return }
                guard values.insert(entry.id).inserted else { return }
                if choices[entry.id] == nil { choices[entry.id] = entry }
                if count { choices[entry.id]?.count += 1 }
            }
            switch grouping {
            case .library:
                let keys = item.documentKeys
                if keys.isEmpty { insert(unassigned) }
                var included = Set<UUID>()
                for key in keys where included.insert(key.library).inserted {
                    let id = key.library
                    let name = libraries[id] ?? (id == item.key?.library ? item.libraryName : nil) ?? "未挂载的知识库"
                    insert(.init(id: id.uuidString, label: name, path: name, count: .zero))
                }
            case .project:
                if let id = item.project?.id, let project = projects[id] {
                    insert(choices[project.id] ?? .init(id: project.id, label: projectLabels.label(for: project),
                        path: project.fullName, count: .zero, pathHint: projectLabels.fullLabel(for: project)))
                } else { insert(unassigned) }
            case .tag:
                if item.tags.isEmpty { insert(unassigned) }
                for tag in item.tags {
                    if let id = tagGroups[tag.id], let entry = choices[id] { insert(entry) }
                }
            }
            return values
        }

        // A tag can hide the ancestor that still supplies a child's schedule.
        // Keep inheritance independent from which rows may actually appear.
        let hierarchy = useHierarchy
            ? try OmniTaskTree(catalog: catalog, items: snapshot, includeCancelled: filter.includesCancelled) : nil
        let showContext = hierarchy != nil && showsPlanTime
        var context = Set<UUID>()

        // No item is expanded into several rows. Multiple selected tags mean OR.
        for item in items where filter.source == nil || item.origin == filter.source {
            try Task.checkCancellation()
            let planned = filter.scope == .review ? (item.original ?? item.planned) : item.planned
            // A follower is visible under its parent, but never becomes a
            // separate daily assignment or an entry in the unscheduled queue.
            let dates: [Date]
            if filter.scope == .unscheduled {
                dates = planned == nil && hierarchy?.schedules[item] == nil ? [cal.startOfDay(for: filter.focus)] : []
            } else if filter.scope != .review, let parts = item.scheduleParts {
                try item.validateStoredParts()
                var seenDays = Set<Date>()
                dates = parts.compactMap { part in
                    let day = cal.startOfDay(for: part.day)
                    return day >= span.start && day < span.end && seenDays.insert(day).inserted ? day : nil
                }
            } else {
                dates = planned.flatMap { $0 >= span.start && $0 < span.end ? [cal.startOfDay(for: $0)] : nil } ?? []
            }
            let inRange = !dates.isEmpty
            let inView = inRange && (item.status.countsAsWork || filter.includesCancelled)
            let canNest = showContext && item.origin == .omniFocus && item.planned == nil &&
                (item.status.countsAsWork || filter.includesCancelled)
            if !inView && preferences.hideEmpty && selected.isEmpty {
                if canNest { context.insert(item.id) }
                if inRange { hiddenCancelled += 1 }
                continue
            }
            let facets = keys(item, count: inView)
            let matches = selected.isEmpty || !selected.isDisjoint(with: facets)
            if canNest && matches { context.insert(item.id) }
            if inRange && !inView && matches {
                hiddenCancelled += 1
            }
            if inView { results.append((item, dates, facets)) }
        }
        // Even the last matching task can disappear after a remote edit. Keep
        // a removable, zero-count choice without exposing a raw remote ID.
        for id in selected where choices[id] == nil {
            try Task.checkCancellation()
            let label = grouping.unavailable
            choices[id] = id == Self.unassigned ? unassigned : PlanBucket(id: id, label: label, path: label, count: .zero)
        }
        var byDay = [Date: [PlanItem]]()
        var availabilities = [UUID: PlanAvailability]()
        var runningIDs = Set<UUID>()
        var executionPhases = [UUID: PlanExecution.Phase]()
        var nextExecutionChange: Date?
        let settings = preferences.effectiveCapacity
        // Determine execution once per assignment before expanding its reservations.
        // The same instant drives the counts, filters, status icons and report.
        func trackExecution(_ item: PlanItem) {
            guard filter.scope != .review, item.isUnfinished else { return }
            let execution = PlanExecution(item, at: now, catalog: catalog, settings: settings)
            executionPhases[item.id] = execution.phase
            if execution.status == .doing { runningIDs.insert(item.id) }
            if let change = execution.nextChange,
               change > now, change < (nextExecutionChange ?? .distantFuture) {
                nextExecutionChange = change
            }
        }
        for row in results where selected.isEmpty || !selected.isDisjoint(with: row.keys) {
            guard let first = row.dates.first else { continue }
            let refDay = filter.scope == .unscheduled ? referenceToday : first
            let availability = derived.availability(for: row.item.id, referenceDay: refDay, calendar: cal)
                ?? PlanTimeModel.availability(
                    for: row.item, referenceDay: refDay, catalog: catalog,
                    projectStatuses: projectStatuses, blockedByDependency: blockedByDep,
                    calendar: cal
                )
            availabilities[row.item.id] = availability
            if filter.hideUnavailable && filter.scope != .review &&
                (row.item.status == .todo || row.item.status == .doing) && !availability.isAvailable {
                hiddenUnavailable += 1
                continue
            }
            trackExecution(row.item)
            for date in row.dates { byDay[date, default: []].append(row.item) }
        }
        let days = try filter.dates.map { date in
            let assigned = (byDay[date] ?? []).sorted { left, right in
                ordered(left, right) { item in
                    derived.action(for: item.id)?.effectiveDue ?? item.due
                }
            }
            let outline = try hierarchy.map { try PlanCalendarOutline(items: assigned, tree: $0, context: context) }
            if let outline {
                for row in outline.rows where availabilities[row.id] == nil {
                    let availability = PlanTimeModel.availability(
                        for: row.item, referenceDay: date, catalog: catalog,
                        projectStatuses: projectStatuses, blockedByDependency: blockedByDep,
                        calendar: cal
                    )
                    availabilities[row.id] = availability
                    trackExecution(row.item)
                }
            }
            return PlanDay(date: date, items: assigned, outline: outline, runningIDs: runningIDs)
        }
        let all = PlanDay.uniqueItems(in: days)
        let dayCapacities = DayCapacityEngine.summarize(
            days: filter.dates,
            items: all,
            allItems: snapshot,
            catalog: catalog,
            timeIndex: timeIndex,
            settings: settings,
            busy: busy,
            calendar: cal
        )
        let needsOmniMetaRefresh = catalog != nil && catalog?.taskMeta == nil &&
            snapshot.contains { $0.origin == .omniFocus && !$0.missing }
        if hierarchy != nil {
            let displayed = days.reduce(Int.zero) { $0 + $1.outline.rows.count }
            PlanArchivePolicy.log.debug("Calendar hierarchy built, assigned=\(all.count), displayed=\(displayed)")
        }
        let chooserBuckets = choices.values.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            if a.pinned && b.pinned { return (pins[a.id] ?? .max) < (pins[b.id] ?? .max) }
            if a.count != b.count { return a.count > b.count }
            let result = a.path.localizedStandardCompare(b.path)
            return result == .orderedSame ? a.id < b.id : result == .orderedAscending
        }
        let buckets = grouping == .tag && preferences.hideEmpty
            ? chooserBuckets.filter { $0.count > .zero || selected.contains($0.id) } : chooserBuckets
        let effectiveDues = derived.actions.compactMapValues(\.effectiveDue)
        return Self(days: days, buckets: buckets, chooserBuckets: chooserBuckets,
                    projectLabels: projectLabels, stats: PlanStats(all, runningIDs: runningIDs), count: results.count,
                    hiddenCancelled: hiddenCancelled, hiddenUnavailable: hiddenUnavailable,
                    includesCancelled: filter.includesCancelled,
                    tree: tree, selected: selected, rows: all,
                    timeIndex: timeIndex, dayCapacities: dayCapacities, availabilities: availabilities,
                    needsOmniMetaRefresh: needsOmniMetaRefresh,
                    customer: filter.customer, customerLabel: customer?.label, workScope: work,
                    workNeedsCatalog: preferences.workScope.requiresCatalog,
                    runningIDs: runningIDs, executionPhases: executionPhases, nextExecutionChange: nextExecutionChange,
                    derived: derived, effectiveDues: effectiveDues)
    }

    private static func ordered(_ a: PlanItem, _ b: PlanItem,
                                effectiveDue: (PlanItem) -> Date?) -> Bool {
        if a.extra != b.extra { return !a.extra }
        if a.status != b.status { return priority(a.status) < priority(b.status) }
        let leftDue = effectiveDue(a), rightDue = effectiveDue(b)
        if leftDue != rightDue { return (leftDue ?? .distantFuture) < (rightDue ?? .distantFuture) }
        return a.title.localizedStandardCompare(b.title) == .orderedAscending
    }

    private static func priority(_ status: PlanStatus) -> Int {
        switch status {
        case .doing: 0
        case .todo: 1
        case .done: 2
        case .cancelled: 3
        }
    }
}
