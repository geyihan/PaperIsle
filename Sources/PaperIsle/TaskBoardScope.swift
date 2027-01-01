import Foundation
import IsleCore

/// A card belongs to one execution, even when the remote task keeps its ID.
/// The scope includes hidden-by-filter cards so a search cannot free capacity.
struct TaskBoardScope: Sendable {
    struct Card: Identifiable, Sendable {
        let item: PlanItem
        var parent: String?
        let action: ActionState?
        let deadline: Date?
        let execution: PlanStatus
        var phase: PlanExecution.Phase = .unscheduled
        var schedule: OmniPlanSchedule? = nil
        var explicitEnd: Date? = nil
        var estimatedMinutes: Int? = nil
        var inheritedDay: Date? { schedule?.inherited == true ? schedule?.day : nil }
        var isHistorical = false
        var closedProject = false
        var headingTitle: String?
        var projectLabel: String {
            let label = item.project?.fullName ?? item.origin.label
            return headingTitle.map { label + PlanPolicy.separator + $0 } ?? label
        }
        var id: UUID { item.reviewIdentity }
        var finished: Bool { item.status == .done }
    }

    /// Group headers are not executable cards. An eligible group's own
    /// time is still counted exactly once, even when several lanes show it.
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
    /// Direct execution-to-execution edges only. Neither a hidden ancestor nor
    /// its name may be recovered by walking through a filtered-out group.
    let parentLinks: [UUID: UUID]
    let parentTitles: [UUID: String]
    /// Leaf-only keys for sibling sorting. A filter may hide the heading
    /// without making tasks from different branches siblings.
    let sortParents: [UUID: UUID]
    let waitingTag: String?
    let nextChange: Date?

    init(items: [PlanItem], catalog: OmniCatalog?, version: UUID, enabled: Bool,
         preferences: PlanPreferences = .init(), dependencies: [PlanDependency] = [],
         rules: ActionRules = .init(), filter: PlanFilter = .init(), now: Date,
         includeCompletedHistory: Bool = false,
         derivedSnapshot: PlanDerivedSnapshot? = nil) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try Task.checkCancellation()
        let directory = enabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: directory)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        try PlanDependencyValidator.validate(dependencies, items: items)
        try PlanWorkLog.validate(items)
        let derived = try derivedSnapshot ?? PlanDerivedSnapshot(
            items: items, catalog: directory, preferences: preferences,
            dependencies: dependencies, now: now, generation: version
        )
        try derived.requireCompatible(with: version)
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
        // ActionSnapshot validated the complete local tree and remote catalog.
        // Apply the same access rules to both endpoints, independently of the
        // order in which tasks arrived from the archive.
        func eligible(_ item: PlanItem) -> (historical: Bool, closed: Bool)? {
            guard !item.missing, item.status.countsAsWork, work.includes(item) else { return nil }
            guard let id = item.remoteID else { return (false, false) }
            let closedProject = item.project.map { closed.contains($0.id) } ?? false
            let historical = historicalIDs.contains(id)
            guard item.project.map({ !dropped.contains($0.id) }) ?? true,
                  !(historical || closedProject) || (includeCompletedHistory && item.status == .done)
            else { return nil }
            return (historical, closedProject)
        }
        var links = [UUID: UUID](), titles = [UUID: String](), sorting = [UUID: UUID]()
        let settings = preferences.effectiveCapacity
        var nextChange: Date?
        for item in external + items.filter({ $0.origin != .omniFocus }) {
            try Task.checkCancellation()
            guard let membership = eligible(item) else { continue }
            let isGroup = item.remoteID.map(parents.contains) ?? groups.contains(item.id)
            let action = graph.actions[item.id]
            guard isGroup || item.status == .done || action != nil else { continue }
            let included = selected.contains(item.id)
            let direct = item.localParentID.flatMap { local[$0] }
                ?? item.remoteID.flatMap { directory?.parents[$0] }.flatMap { remote[$0] }
            var parent: String?
            if let direct, let ancestor = eligible(direct), ancestor.historical == membership.historical {
                if !isGroup { sorting[item.reviewIdentity] = direct.reviewIdentity }
                if included && selected.contains(direct.id) {
                    links[item.reviewIdentity] = direct.reviewIdentity
                    parent = direct.title
                } else if !included {
                    // Hidden cards are retained for capacity and saved ordering.
                    // They cannot supply headings or search matches.
                    parent = direct.title
                }
            }
            if isGroup {
                guard included else { continue }
                titles[item.reviewIdentity] = item.title
                if item.workLog != nil {
                    loggedParents.append(LoggedParent(item: item, parent: parent))
                }
                continue
            }
            // Only project progress for display. Editors, dependency checks and
            // external writes use the unchanged task from the authorized scope.
            let execution = PlanExecution(item, at: now, catalog: directory, settings: settings)
            // A hidden card also occupies a place in the lane's work limit.
            if let change = execution.nextChange, change > now {
                nextChange = min(nextChange ?? change, change)
            }
            let schedule = schedules[item]
            let explicitEnd = TaskBoardPeriod.explicitEnd(for: item, schedule: schedule, catalog: directory,
                                                          settings: settings)
            let card = Card(item: item, parent: parent, action: action?.state,
                            deadline: derived.action(for: item.id)?.effectiveDue ?? action?.due ?? item.due,
                            execution: execution.status, phase: execution.phase,
                            schedule: schedule, explicitEnd: explicitEnd,
                            estimatedMinutes: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: directory),
                            isHistorical: membership.historical, closedProject: membership.closed,
                            headingTitle: included ? preferences.projectHeadings?.heading(for: item)?.title : nil)
            cards[card.id] = card
            order.append(card.id)
            if included { visible.insert(card.id) }
        }
        self.version = version
        self.now = now
        self.enabled = enabled
        self.filter = filter
        self.retained = retained
        self.historicalIDs = historicalIDs
        self.loggedParents = loggedParents
        self.parentLinks = links
        self.parentTitles = titles
        self.sortParents = sorting
        self.waitingTag = graph.rules.waitingTag
        self.cards = cards
        self.order = order
        self.visible = visible
        self.nextChange = nextChange
    }
}
