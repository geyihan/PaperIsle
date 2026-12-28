import Foundation
import IsleCore

/// A card belongs to one execution, even when the remote task keeps its ID.
/// The scope includes hidden-by-filter cards so a search cannot free capacity.
struct TaskBoardScope: Sendable {
    struct Card: Identifiable, Sendable {
        let item: PlanItem
        let parent: String?
        let action: ActionState?
        let deadline: Date?
        let execution: PlanStatus
        var schedule: OmniPlanSchedule? = nil
        var explicitEnd: Date? = nil
        var estimatedMinutes: Int? = nil
        var inheritedDay: Date? { schedule?.inherited == true ? schedule?.day : nil }
        var isHistorical = false
        var closedProject = false
        var id: UUID { item.reviewIdentity }
        var finished: Bool { item.status == .done }
    }

    /// Adding a subtask retires the parent's card, not its own recorded time.
    struct LoggedParent: Sendable {
        let item: PlanItem
        let parent: String?
    }

    let version: UUID
    let now: Date
    let enabled: Bool
    let filter: PlanFilter
    let cards: [UUID: Card]
    let order: [UUID]
    let visible: Set<UUID>
    let retained: Set<UUID>
    let historicalIDs: Set<String>
    let loggedParents: [LoggedParent]
    let nextChange: Date?

    init(items: [PlanItem], catalog: OmniCatalog?, version: UUID, enabled: Bool,
         preferences: PlanPreferences = .init(), dependencies: [PlanDependency] = [],
         rules: ActionRules = .init(), filter: PlanFilter = .init(), now: Date,
         includeCompletedHistory: Bool = false) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try Task.checkCancellation()
        let directory = enabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: directory)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        try PlanDependencyValidator.validate(dependencies, items: items)
        try PlanWorkLog.validate(items)
        let graph = try ActionSnapshot(items: items, catalog: directory, preferences: preferences,
                                       dependencies: dependencies, rules: rules, now: now)
        // Scope is independent of the displayed period. Hidden dates still
        // consume capacity and retain their positions in the board archive.
        let (filtered, schedules) = try DayRoutineModel.inScopeItems(items, catalog: directory,
                                                                     preferences: preferences, filter: filter)
        let selected = Set(filtered.map(\.id))
        var local = [UUID:PlanItem](), remote = [String:PlanItem]()
        var retained = Set<UUID>()
        for row in items {
            try Task.checkCancellation()
            guard retained.insert(row.reviewIdentity).inserted else { throw PlanArchivePolicy.invalidSync }
            if row.origin == .local { local[row.id] = row }
            if enabled, !row.missing, let id = row.remoteID { remote[id] = row }
        }
        let parents = Set(directory?.parents.values.map { $0 } ?? [])
        let groups = Set(items.compactMap(\.localParentID))
        let closed = Set((directory?.projects ?? []).compactMap { $0.status == .done ? $0.id : nil })
        let dropped = Set((directory?.projects ?? []).compactMap { $0.status == .dropped ? $0.id : nil })
        var cards = [UUID:Card](), order = [UUID](), visible = Set<UUID>()
        var loggedParents = [LoggedParent]()
        let external = directory?.taskIDs.compactMap { remote[$0] } ?? []
        // A historical parent makes its entire subtree historical, including
        // ordinary child IDs. Scheduling and the board must agree on that set.
        let access = OmniCompletionAccess(enabled: enabled, catalog: directory)
        let historicalIDs = Set(directory?.taskIDs.filter { access.isHistorical($0) } ?? [])
        let settings = preferences.effectiveCapacity
        var nextChange: Date?
        for item in external + items.filter({ $0.origin != .omniFocus }) {
            try Task.checkCancellation()
            guard !item.missing, item.status.countsAsWork, work.includes(item) else { continue }
            var isGroup = groups.contains(item.id)
            var parent = item.localParentID.flatMap { local[$0]?.title }
            var historical = false, closedProject = false
            if let id = item.remoteID {
                closedProject = item.project.map { closed.contains($0.id) } ?? false
                historical = historicalIDs.contains(id)
                guard item.project.map({ !dropped.contains($0.id) }) ?? true,
                      !(historical || closedProject) || (includeCompletedHistory && item.status == .done)
                else { continue }
                isGroup = parents.contains(id)
                parent = directory?.parents[id].flatMap { remote[$0]?.title }
            }
            if isGroup {
                if item.workLog != nil, selected.contains(item.id) {
                    loggedParents.append(LoggedParent(item: item, parent: parent))
                }
                continue
            }
            let action = graph.actions[item.id]
            guard item.status == .done || action != nil else { continue }
            // Only project progress for display. Editors, dependency checks and
            // external writes use the unchanged task from the authorized scope.
            let execution = PlanExecution(item, at: now, catalog: directory, settings: settings)
            // A hidden card also occupies a place in the lane's work limit.
            if action?.state != .waiting, let change = execution.nextChange, change > now {
                nextChange = min(nextChange ?? change, change)
            }
            let schedule = schedules[item]
            let explicitEnd: Date?
            if item.scheduleParts == nil, let days = item.durationDays,
               days > PlanCapacitySettings.durationDaysRange.lowerBound, let start = item.planned ?? schedule?.day {
                explicitEnd = GanttScheduleSpan.resolve(for: item, planned: start, catalog: directory,
                                                        settings: settings)?.estimatedEnd
            } else {
                explicitEnd = nil
            }
            let card = Card(item: item, parent: parent, action: action?.state,
                            deadline: action?.due ?? item.due, execution: execution.status,
                            schedule: schedule, explicitEnd: explicitEnd,
                            estimatedMinutes: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: directory),
                            isHistorical: historical, closedProject: closedProject)
            cards[card.id] = card
            order.append(card.id)
            if selected.contains(item.id) { visible.insert(card.id) }
        }
        self.version = version
        self.now = now
        self.enabled = enabled
        self.filter = filter
        self.retained = retained
        self.historicalIDs = historicalIDs
        self.loggedParents = loggedParents
        self.cards = cards
        self.order = order
        self.visible = visible
        self.nextChange = nextChange
    }
}
