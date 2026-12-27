import Foundation
import IsleCore

struct ActionRules: Codable, Equatable, Sendable {
    enum Limits {
        static let stale = 1...365, moves = 1...PlanPolicy.maxMoves, follow = 1...60
        static let count = 1...5, defaultCount = 3
        static let stalled = 14, backlog = 30, churn = 3, workdays = 2
        static let recent = 7, hours = 48, promptMoves = 2
        static let tick: TimeInterval = 60
    }
    var stalled = Limits.stalled, backlog = Limits.backlog, churn = Limits.churn
    var followDays = Limits.workdays, count = Limits.defaultCount
    var waitingTag: String?
    var recommend = true, attach = true

    func validate() throws {
        guard Limits.stale.contains(stalled), Limits.stale.contains(backlog),
              Limits.moves.contains(churn), Limits.follow.contains(followDays),
              Limits.count.contains(count), waitingTag.map({ TaskLinkPolicy.validID($0) &&
                  !TaskLinkPolicy.isOccurrenceID($0) }) ?? true
        else { throw PlanPolicy.invalid }
    }
}

enum ActionState: Equatable, Sendable {
    case ready, waiting, blocked, deferred, paused, unknown
}

struct ProjectActivity: Sendable, Identifiable {
    var id: String { project.id }
    let project: OmniCatalog.Project
    var total = 0, finished = 0, overdue = 0
    var latest: Date?
    var unknownCompletion = false
    var open = [UUID]()
    var available = [UUID]()
    var materials = [EntryKey]()
}

/// Always build from the full current archive. Date, tag and search filters
/// can restrict displayed actions, never change the project's health.
struct ActionSnapshot: Sendable {
    struct Action: Identifiable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let state: ActionState
        let due: Date?
        let modified: Date?
        let added: Date?
        let deferDate: Date?
        let flagged: Bool
        let next: Bool
        let moves: Int
    }
    let now: Date
    let rules: ActionRules
    private(set) var projects = [String: ProjectActivity]()
    private(set) var actions = [UUID: Action]()
    private(set) var ordered = [UUID]()

    init(items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences = .init(),
         dependencies: [PlanDependency] = [], rules: ActionRules = .init(), now: Date,
         briefing: BriefingScope? = nil) throws {
        self.now = now
        self.rules = rules
        try rules.validate()
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems, dependencies.count <= PlanPolicy.maxDependencies
        else { throw PlanArchivePolicy.full }
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        try catalog?.validate(items: items)
        let local = try items.contains(where: { $0.localParentID != nil }) ? LocalTaskTree(items) : nil
        let blocked = PlanTimeModel.blockedSuccessors(dependencies: dependencies, items: items)
        let groups = Set(catalog?.parents.values.map { $0 } ?? [])
        let localGroups = Set(items.compactMap(\.localParentID))
        var ids = Set<UUID>(), byRemote = [String: PlanItem]()
        for item in items {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            try item.validate()
            if let id = item.remoteID, !item.missing { byRemote[id] = item }
        }
        if let briefing {
            guard briefing.now == now, briefing.activityIDs.isSubset(of: ids) else { throw PlanArchivePolicy.stale }
        }
        for project in catalog?.projects ?? [] where scope.allowsProject(project.id) {
            projects[project.id] = ProjectActivity(project: project)
        }
        for item in items where item.origin == .omniFocus && item.missing {
            if let key = item.project?.id { projects[key]?.unknownCompletion = true }
        }
        // Use source order to handle sequential siblings, including nested groups.
        var occupied = Set<String>(), sequentialBlocks = Set<String>()
        for id in catalog?.taskIDs ?? [] {
            guard let item = byRemote[id], item.status == .todo || item.status == .doing else { continue }
            if let parent = catalog?.parents[id] {
                if catalog?.taskMeta?[parent]?.sequential == true,
                   !occupied.insert("t" + parent).inserted { sequentialBlocks.insert(id) }
            } else if let project = item.project?.id, projects[project]?.project.sequential == true,
                      !occupied.insert("p" + project).inserted { sequentialBlocks.insert(id) }
        }
        let source = (catalog?.taskIDs.compactMap { byRemote[$0] } ?? []) + items.filter { $0.origin != .omniFocus }
        var materialSets = [String: Set<EntryKey>]()
        for item in source where scope.includes(item) && !item.missing && item.status != .cancelled {
            try Task.checkCancellation()
            // A briefing is read-only. Its outline may promote a parent whose
            // children were all cancelled, and may include local project work.
            // Keep the full ancestry above for deadline and availability checks.
            if let briefing, !briefing.activityIDs.contains(item.id) { continue }
            let key = item.origin == .omniFocus || briefing != nil ? item.project?.id : nil
            if let key {
                for document in item.documentKeys where materialSets[key, default: []].insert(document).inserted {
                    projects[key]?.materials.append(document)
                }
            }
            if briefing == nil, localGroups.contains(item.id) || item.remoteID.map(groups.contains) == true { continue }
            if let key, !item.extra {
                projects[key]?.total += 1
                if item.status == .done { projects[key]?.finished += 1 }
            }
            if item.status == .done {
                if let key {
                    if let date = item.completed, date <= now {
                        let previous = projects[key]?.latest ?? .distantPast
                        projects[key]?.latest = max(previous, date)
                    } else { projects[key]?.unknownCompletion = true }
                }
                continue
            }
            var state: ActionState = blocked.contains(item.id) ? .blocked : .ready
            let project = item.project.flatMap { projects[$0.id]?.project }
            let meta = item.remoteID.flatMap { catalog?.taskMeta?[$0] }
            let revision = item.remoteID.flatMap { catalog?.completionStates?[$0] }
            var due = [item.due, meta?.effectiveDueDate, project?.dueDate].compactMap { $0 }.min()
            var deferred = project?.deferDate
            if let remote = item.remoteID {
                guard let catalog, revision?.past != true, !TaskLinkPolicy.isOccurrenceID(remote),
                      project?.status != .done, project?.status != .dropped else { continue }
                var current: String? = remote
                var closedInPath = false
                var uncertain = (key != nil && project?.status == nil) || revision == nil
                while let id = current {
                    guard let node = byRemote[id], let info = catalog.taskMeta?[id] else {
                        uncertain = true
                        // Older archives lack availability metadata. A report
                        // can still prove explicit deadlines on the parent path.
                        guard briefing != nil, let ancestor = byRemote[id] else { break }
                        due = [due, ancestor.due].compactMap { $0 }.min()
                        current = catalog.parents[id]
                        continue
                    }
                    due = [due, node.due, info.effectiveDueDate].compactMap { $0 }.min()
                    deferred = [deferred, info.deferDate, info.effectiveDeferDate].compactMap { $0 }.max()
                    for tag in node.tags {
                        let status = catalog.tagMeta?[tag.id]
                        if status?.status == .onHold || status?.status == .dropped ||
                            status?.allowsNextAction == false || catalog.droppedTagIDs?.contains(tag.id) == true {
                            state = .blocked
                        } else if status?.status == nil {
                            uncertain = true
                        }
                    }
                    if node.status == .done || node.status == .cancelled || info.availability == .completed ||
                        info.availability == .dropped || catalog.completionStates?[id]?.past == true ||
                        TaskLinkPolicy.isOccurrenceID(id) { closedInPath = true }
                    if sequentialBlocks.contains(id) || blocked.contains(node.id) || closedInPath ||
                        info.availability == .blocked { state = .blocked }
                    current = catalog.parents[id]
                }
                if let deferred, deferred > now { state = .deferred }
                if !closedInPath, let tag = rules.waitingTag, item.tags.contains(where: { $0.id == tag }),
                   catalog.tagMeta?[tag]?.status == .onHold { state = .waiting }
                if project?.status == .onHold { state = .paused }
                if uncertain { state = .unknown }
            } else {
                var parent = item.localParentID
                while let id = parent, let ancestor = local?.records[id] {
                    if !LocalTaskTree.open(ancestor.status) || blocked.contains(id) { state = .blocked }
                    due = [due, ancestor.due].compactMap { $0 }.min()
                    parent = ancestor.localParentID
                }
                if let deferred, deferred > now { state = .deferred }
                if let project {
                    if project.status == nil { state = .unknown }
                    else if project.status != .active { state = .paused }
                }
            }
            let changed = revision?.modified.map { Date(timeIntervalSince1970: Double($0) / Self.milliseconds) }
            let action = Action(item: item, state: state, due: due, modified: changed, added: meta?.addedAt,
                                deferDate: deferred, flagged: meta?.flagged == true, next: meta?.availability == .next,
                                moves: item.moves.filter { $0.reason != PlanArchivePolicy.remoteMove }.count)
            actions[item.id] = action
            ordered.append(item.id)
            if let key {
                projects[key]?.open.append(item.id)
                if state == .ready { projects[key]?.available.append(item.id) }
                if let due, due < now { projects[key]?.overdue += 1 }
            }
        }
    }
    private static let milliseconds = 1_000.0
}
