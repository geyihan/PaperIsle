import Foundation
import IsleCore

extension PlanQuadrantHorizon {
    func window(on start: Date, calendar: Calendar) throws -> Range<Date>? {
        switch self {
        case .allActive, .noDate: return nil
        case .today, .currentWeek:
            let unit: Calendar.Component = self == .today ? .day : .weekOfYear
            guard let span = calendar.dateInterval(of: unit, for: start) else { throw PlanPolicy.invalid }
            return span.start..<span.end
        case .nextSevenDays:
            guard let end = calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: start),
                  end > start else { throw PlanPolicy.invalid }
            return start..<end
        }
    }
}

/// Independent of calendar pagination. Build the hierarchy and dependency indexes
/// once per request, even when a filtered view hides a task's ancestors.
struct PlanQuadrantProjection: Sendable {
    struct Row: Identifiable, Sendable {
        let item: PlanItem
        let conflict: Bool
        let parentOnly: Bool
        let availability: PlanAvailability
        let effectiveDue: Date?
        var parentID: UUID? = nil
        var fallback: PlanQuadrant? = nil
        var inherited = false
        var depth = Int.zero
        var hasChildren = false
        var id: UUID { item.id }
    }

    private typealias Classification = (quadrant: PlanQuadrant?, conflict: Bool, parentOnly: Bool)
    private enum Hierarchy {
        static let directStep = 1
    }

    private enum Order: Int { case overdue, imminent, scheduled, deadline, remaining, completed }
    private struct Ranked {
        let row: Row
        let index: Int
        let order: Order
        let date: Date

        init(_ row: Row, at index: Int, today: Date, soon: Date) {
            self.row = row
            self.index = index
            let task = row.item
            if task.status == .done {
                order = .completed
                date = task.completed ?? .distantPast
            } else if let due = row.effectiveDue, due < soon {
                order = due < today ? .overdue : .imminent
                date = due
            } else if let planned = task.planned {
                order = .scheduled
                date = planned
            } else if let due = row.effectiveDue {
                order = .deadline
                date = due
            } else {
                order = .remaining
                date = .distantFuture
            }
        }

        static func before(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.order != rhs.order { return lhs.order.rawValue < rhs.order.rawValue }
            if lhs.date == rhs.date { return lhs.index < rhs.index }
            return lhs.order == .completed ? lhs.date > rhs.date : lhs.date < rhs.date
        }
    }

    let buckets: [PlanQuadrant: [Row]]
    let unassigned: [Row]
    let projectLabels: PlanProjectLabels

    static func build(items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter, catalog: OmniCatalog?,
                      dependencies: [PlanDependency] = [], config: PlanQuadrantConfig, query: String = "",
                      today: Date = .now, omniEnabled: Bool = true,
                      projectDisplay: PlanProjectDisplay = .automatic,
                      period: TaskBoardPeriod? = nil, now: Date = .now) throws -> Self {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try config.validate()
        try PlanPolicy.validateDate(today)
        try period?.validate()
        try PlanPolicy.validateDate(now)
        try PlanPolicy.checkInput(query, "四象限搜索", limit: PlanPolicy.maxTitle)
        let term = query.clean
        let cal = PlanPolicy.calendar
        let day = cal.startOfDay(for: today)
        guard let tomorrow = cal.dateInterval(of: .day, for: day)?.end,
              let soon = cal.dateInterval(of: .day, for: tomorrow)?.end else { throw PlanPolicy.invalid }
        // Paging is ephemeral. The saved horizon still applies when no cursor is supplied.
        let dateInterval = try period?.interval ?? config.horizon.window(on: day, calendar: cal).map {
            DateInterval(start: $0.lowerBound, end: $0.upperBound)
        }
        let needsSchedule = dateInterval != nil || config.horizon == .noDate
        if dateInterval != nil { try PlanWorkLog.validate(items) }
        let source = omniEnabled ? catalog : nil
        let selected = try filter.validatedSelection(preferences: preferences)
        let work = try preferences.workScope.resolve(catalog: source)
        let customer = try filter.customerResolution(in: source, work: work)
        let hasHierarchy = items.contains(where: { $0.localParentID != nil }) || source?.parents.isEmpty == false
        // OmniTaskTree validates the complete catalog before following parent links.
        let tree = hasHierarchy ? try OmniTaskTree(catalog: source, items: items) : nil
        if tree == nil && (work.active || customer != nil) { try source?.validate(items: items) }
        var parents = [String: String]()
        if preferences.group == .tag && !selected.isEmpty {
            let candidates = omniEnabled ? items : items.filter { $0.origin != .omniFocus }
            parents = try PlanTagTree.scoped(candidates, catalog: source, customer: customer, work: work).parent
        }
        let access = OmniCompletionAccess(enabled: omniEnabled, catalog: source, items: items)
        let timing = PlanTimeIndex(items: items, catalog: source, dependencies: dependencies)
        // The board and quadrants share effective deadlines. A leaf-only action
        // index must never decide which parent rows are visible in quadrants.
        // Even without a date filter, an earlier parent/project deadline
        // affects ordering and grouping. Flat local lists only have own dates.
        let needsGraph = !work.unavailable && (hasHierarchy || source != nil) &&
            (needsSchedule || (hasHierarchy && items.contains { $0.due != nil }) ||
             source?.projects.contains { $0.dueDate != nil } == true ||
             source?.taskMeta?.values.contains { $0.effectiveDueDate != nil } == true)
        let graph = needsGraph ? try ActionSnapshot(items: items, catalog: source, preferences: preferences,
                                                    dependencies: dependencies, now: now) : nil
        let settings = preferences.effectiveCapacity
        func matchesHorizon(_ item: PlanItem, deadline: Date?) -> Bool {
            guard needsSchedule else { return true }
            let schedule = tree?.schedules[item]
            let inheritedDay = schedule?.inherited == true ? schedule?.day : nil
            guard let dateInterval else {
                return item.planned == nil && inheritedDay == nil && item.scheduleParts == nil && deadline == nil
            }
            let explicitEnd = TaskBoardPeriod.explicitEnd(for: item, schedule: schedule, catalog: source,
                                                          settings: settings)
            return TaskBoardPeriod.metrics(in: dateInterval, for: item, inheritedDay: inheritedDay,
                                           explicitEnd: explicitEnd, deadline: deadline, now: now).inPeriod
        }
        let currentProjects = try source?.projectFacets() ?? []
        let byProject = Dictionary(currentProjects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var byTag = [String: PlanFacet]()
        if !term.isEmpty {
            for tag in source?.tags ?? [] { byTag[tag.id] = tag }
        }
        func isEligible(_ item: PlanItem) -> Bool {
            guard !item.missing, item.status != .cancelled,
                  item.origin != .omniFocus || omniEnabled,
                  filter.source == nil || filter.source == item.origin,
                  work.includes(item), customer?.includes(item) ?? true else { return false }
            if item.origin == .omniFocus {
                guard let id = item.remoteID, !TaskLinkPolicy.isOccurrenceID(id), !access.isHistorical(id)
                    else { return false }
            }
            return true
        }
        var seen = Set<UUID>()
        var classifications = [UUID: Classification]()
        if tree != nil {
            classifications.reserveCapacity(items.count)
            for item in items {
                try Task.checkCancellation()
                guard seen.insert(item.id).inserted else { throw PlanPolicy.invalid }
                guard isEligible(item) else { continue }
                classifications[item.id] = config.classify(item.tags)
            }
        }
        func resolveParent(of item: PlanItem, using tree: OmniTaskTree) -> (id: UUID?, fallback: PlanQuadrant?) {
            guard PlanPolicy.maxDepth > Int.zero,
                  let direct = tree.parent(of: item),
                  direct.id != item.id,
                  let directMatch = classifications[direct.id] else { return (nil, nil) }
            if let grade = directMatch.quadrant { return (direct.id, grade) }
            if directMatch.parentOnly { return (direct.id, nil) }
            var current = direct
            var visited: Set<UUID> = [item.id, direct.id]
            for _ in Hierarchy.directStep..<PlanPolicy.maxDepth {
                guard let ancestor = tree.parent(of: current),
                      visited.insert(ancestor.id).inserted,
                      let match = classifications[ancestor.id] else { break }
                if let grade = match.quadrant { return (direct.id, grade) }
                if match.parentOnly { return (direct.id, nil) }
                current = ancestor
            }
            return (direct.id, nil)
        }
        var projects = [String: PlanFacet]()
        var lanes = [PlanQuadrant?: [Ranked]]()
        for (position, item) in items.enumerated() {
            try Task.checkCancellation()
            var indexed: Classification?
            if tree != nil {
                guard let found = classifications[item.id] else { continue }
                indexed = found
            } else {
                guard seen.insert(item.id).inserted else { throw PlanPolicy.invalid }
                guard isEligible(item) else { continue }
            }
            guard config.showCompleted || item.status != .done else { continue }
            if needsSchedule, graph == nil, item.scheduleParts != nil { try item.validateStoredParts() }
            let deadline = graph?.actions[item.id]?.due ?? item.due
            guard matchesHorizon(item, deadline: deadline) else { continue }
            guard PlanProjection.matchesGroup(item, preferences: preferences, selected: selected, tagParents: parents)
                else { continue }
            let current = item.project.map { byProject[$0.id] ?? $0 }
            if !term.isEmpty && !item.title.localizedStandardContains(term) &&
                current?.fullName.localizedStandardContains(term) != true &&
                !item.tags.contains(where: { (byTag[$0.id] ?? $0).fullName.localizedStandardContains(term) }) { continue }
            let state = PlanTimeModel.availability(for: item, referenceDay: day, catalog: source,
                projectStatuses: timing.statuses, blockedByDependency: timing.blocked, calendar: cal)
            if config.hideUnavailable && item.status != .done && !state.isAvailable { continue }
            if let current { projects[current.id] = current }
            let match = indexed ?? config.classify(item.tags)
            var relation: (id: UUID?, fallback: PlanQuadrant?) = (nil, nil)
            if let tree { relation = resolveParent(of: item, using: tree) }
            let inherited = match.quadrant == nil && !match.parentOnly && relation.fallback != nil
            let effective = inherited ? relation.fallback : match.quadrant
            let row = Row(item: item, conflict: match.conflict, parentOnly: match.parentOnly, availability: state,
                effectiveDue: deadline, parentID: relation.id, fallback: relation.fallback, inherited: inherited)
            lanes[effective, default: []].append(Ranked(row, at: position, today: day, soon: soon))
        }
        let labels = try PlanProjectLabels(projects: Array(projects.values), display: projectDisplay)
        func ordered(_ q: PlanQuadrant?) throws -> [Row] {
            try Task.checkCancellation()
            return (lanes[q] ?? []).sorted(by: Ranked.before).map(\.row)
        }
        var cards = [PlanQuadrant: [Row]]()
        for q in PlanQuadrant.allCases { cards[q] = try ordered(q) }
        return try Self(buckets: cards, unassigned: ordered(nil), projectLabels: labels)
    }
}
