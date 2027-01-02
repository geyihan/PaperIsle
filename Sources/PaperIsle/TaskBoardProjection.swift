import Foundation
import IsleCore
import IslePlanning
import OSLog

struct TaskBoardProjection: Sendable {
    struct Lane: Identifiable, Sendable {
        let column: TaskBoardState.Column
        var id: TaskBoardLane { column.id }
        let all: [UUID]
        let shown: [UUID]
        let outline: TaskBoardOutline
        fileprivate let hasGroups: Bool
        fileprivate let peers: [UUID?: [UUID]]
        var full: Bool { column.limit.map { all.count >= $0 } ?? false }
    }

    /// Keep full lane membership for placement and work-in-progress limits.
    /// Restrict only the projected executions, including summary and parent work.
    enum WeekScope: Equatable, Sendable {
        case calendar
        case all
        case unassigned
        case week(Int)

        func matches(_ candidateWeekIndex: Int?) -> Bool {
            switch self {
            case .calendar, .all:
                return true
            case .unassigned:
                return candidateWeekIndex == nil
            case .week(let index):
                return GoalCyclePolicy.executionWeeksRange.contains(index) && candidateWeekIndex == index
            }
        }
    }

    struct GoalFilter: Sendable {
        let instances: Set<UUID>
        let authorized: Set<UUID>
        let weekScope: WeekScope

        init(goalID: UUID, links: [GoalTaskLink], items: [PlanItem], scope: PlanWorkScope.Resolution,
             omniEnabled: Bool, mountedLibraries: Set<UUID>, weekScope: WeekScope = .calendar) throws {
            guard !scope.unavailable else { throw PlanWorkScope.unavailable }
            self.weekScope = weekScope
            var origins = [UUID: GoalSourceOrigin]()
            for item in items {
                try Task.checkCancellation()
                guard !item.missing, GoalTaskAccess.allows(item, scope: scope, omniEnabled: omniEnabled,
                                                           mountedLibraryIDs: mountedLibraries) else { continue }
                origins[item.reviewIdentity] = GoalStore.sourceOrigin(for: item.origin)
            }
            authorized = Set(origins.keys)
            var matches = Set<UUID>()
            for link in links where link.isActive && link.goalID == goalID {
                try Task.checkCancellation()
                guard origins[link.reviewIdentity] == link.origin,
                      link.sourceDocumentKey.map({ mountedLibraries.contains($0.library) }) != false,
                      weekScope.matches(link.candidateWeekIndex) else { continue }
                matches.insert(link.reviewIdentity)
            }
            instances = matches
        }
    }

    let goalFilter: GoalFilter?
    let lanes: [Lane]
    let done: [UUID]
    let completedOutline: TaskBoardOutline
    private let parents: [UUID: UUID]
    let location: [UUID:TaskBoardLane]
    // Only visible manual positions can be released. A pin remains a pin
    // when its current column happens to match the inferred status.
    let automaticTargets: [UUID: TaskBoardLane]
    let displayed: Set<UUID>
    let summary: TaskBoardPeriod.Summary
    let metrics: [UUID: TaskBoardPeriod.Metrics]
    var onlyFinished: Bool { !done.isEmpty && done.count == displayed.count }
    let ordinal: [UUID:Int]
    private let retained: Set<UUID>
    private let externalVersion: UUID?
    let query: String
    private let state: TaskBoardState
    private let displaySort: TaskBoardSortPreset

    private static func inferred(_ card: TaskBoardScope.Card) -> TaskBoardLane {
        if card.action == .waiting { return .waiting }
        return card.execution == .doing ? .doing : .queue
    }

    init(scope: TaskBoardScope, state: TaskBoardState, query: String = "", period: TaskBoardPeriod? = nil,
         sort: TaskBoardSortPreset = .manual, goalFilter: GoalFilter? = nil) throws {
        try Task.checkCancellation()
        try state.validate()
        try period?.validate()
        try PlanPolicy.checkInput(query, "看板搜索", limit: PlanPolicy.maxTitle)
        self.goalFilter = goalFilter
        let text = query.clean
        let parentLinks: [UUID: UUID]
        if let goalFilter {
            parentLinks = scope.parentLinks.filter { goalFilter.authorized.contains($0.value) }
        } else {
            parentLinks = scope.parentLinks
        }
        // Only the scoped links can participate in a title search. Cache each
        // parent match once even when a project has many visible descendants.
        var matchingParents = Set<UUID>()
        if !text.isEmpty {
            for (id, title) in scope.parentTitles {
                try Task.checkCancellation()
                guard goalFilter?.authorized.contains(id) != false else { continue }
                if title.localizedCaseInsensitiveContains(text) { matchingParents.insert(id) }
            }
        }
        func matches(_ item: PlanItem) -> Bool {
            guard goalFilter?.instances.contains(item.reviewIdentity) != false else { return false }
            if text.isEmpty || item.title.localizedCaseInsensitiveContains(text) ||
                scope.cards[item.reviewIdentity]?.headingTitle?.localizedCaseInsensitiveContains(text) == true ||
                item.project?.fullName.localizedCaseInsensitiveContains(text) == true { return true }
            guard !matchingParents.isEmpty else { return false }
            var current = item.reviewIdentity
            for _ in .zero..<PlanPolicy.maxDepth {
                guard let parent = parentLinks[current] else { break }
                if matchingParents.contains(parent) { return true }
                current = parent
            }
            return false
        }
        var shown = Set<UUID>(), completed = [UUID]()
        var summary = TaskBoardPeriod.Summary(), metrics = [UUID: TaskBoardPeriod.Metrics]()
        var placement = [UUID:TaskBoardLane]()
        var grouped = [TaskBoardLane:[UUID]]()
        var pinned = [UUID: TaskBoardLane]()
        var targets = [UUID: TaskBoardLane]()
        // Explicit positions come first, including a manual return to queue.
        // A reopened execution regains its position, a new occurrence does not.
        for column in state.columns {
            try Task.checkCancellation()
            let automatic = Set(column.followsStatus ?? [])
            for id in column.positions {
                guard let card = scope.cards[id], !card.finished else { continue }
                let inferred = Self.inferred(card)
                let isAutomatic = automatic.contains(id)
                guard !isAutomatic || inferred == column.id else { continue }
                if !isAutomatic { pinned[id] = inferred }
                placement[id] = column.id
                grouped[column.id, default: []].append(id)
            }
        }
        for id in scope.order {
            try Task.checkCancellation()
            guard let card = scope.cards[id] else { throw TaskBoardPolicy.stale }
            if !card.finished && placement[id] == nil {
                let lane = Self.inferred(card)
                placement[id] = lane
                grouped[lane, default: []].append(id)
            }
            guard scope.visible.contains(id), matches(card.item) else { continue }
            // Date and subset restrict only this view. A completion belongs
            // to one date, while its work can contribute to earlier periods.
            if let period {
                let value = period.metrics(for: card, now: scope.now)
                summary.include(card, metrics: value, lane: placement[id])
                let ignoresCalendar = goalFilter.map { $0.weekScope != .calendar } ?? false
                if !ignoresCalendar, !value.matches(period.subset, lane: placement[id]) { continue }
                metrics[id] = value
            }
            guard shown.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
            if card.finished { completed.append(id) }
            else if let target = pinned[id] { targets[id] = target }
        }
        if let period {
            for group in scope.loggedParents {
                try Task.checkCancellation()
                guard matches(group.item) else { continue }
                summary.includeParent(group.item, seconds: period.actualSeconds(for: group.item, now: scope.now))
            }
            completed.sort {
                (scope.cards[$0]?.item.completed ?? .distantPast) > (scope.cards[$1]?.item.completed ?? .distantPast)
            }
            PlanArchivePolicy.log.debug("Board projected, unit=\(period.unit.rawValue), subset=\(period.subset.rawValue), cards=\(shown.count), done=\(completed.count)")
        }
        if sort != .manual { completed = Self.ordered(completed, sort: sort, scope: scope) }
        parents = scope.sortParents
        completedOutline = try TaskBoardOutline(ids: completed, parents: parentLinks, titles: scope.parentTitles)
        lanes = try state.columns.map { column in
            // Hidden cards still occupy their original slots and WIP capacity.
            let all = grouped[column.id] ?? []
            let ids = Self.ordered(all.filter(shown.contains), sort: sort, scope: scope)
            let outline = try TaskBoardOutline(ids: ids, parents: parentLinks, titles: scope.parentTitles)
            let peers = Dictionary(grouping: ids) { scope.sortParents[$0] }
            let hasGroups = all.contains { scope.sortParents[$0] != nil }
            return Lane(column: column, all: all, shown: ids, outline: outline, hasGroups: hasGroups, peers: peers)
        }
        var ordinal = [UUID:Int]()
        for lane in lanes {
            for ids in lane.peers.values {
                for (index, id) in ids.enumerated() { ordinal[id] = index }
            }
        }
        PlanArchivePolicy.log.debug("Board outline projected, groups=\(scope.parentTitles.count), visible=\(shown.count)")
        self.ordinal = ordinal
        retained = scope.retained
        externalVersion = scope.enabled ? scope.version : nil
        done = completed
        location = placement
        automaticTargets = targets
        displayed = shown
        self.summary = summary
        self.metrics = metrics
        self.query = query
        self.state = state
        self.displaySort = sort
    }

    private static func ordered(_ ids: [UUID], sort: TaskBoardSortPreset, scope: TaskBoardScope) -> [UUID] {
        sort.ordered(ids) { id in
            let card = scope.cards[id]
            let item = card?.item
            let instant = item?.planned.flatMap { day in item?.plannedClock?.exactDate(on: day) }
            return .init(title: item?.title ?? "", planned: instant ?? card?.schedule?.time ?? item?.planned ?? card?.schedule?.day,
                         deadline: card?.deadline, estimate: card?.estimatedMinutes, project: item?.project?.fullName)
        }
    }

    /// The hover card and accessibility hints also read the cached parent
    /// title. Keep the underlying scope intact for placement and undo.
    func displayCard(_ card: TaskBoardScope.Card, in scope: TaskBoardScope) -> TaskBoardScope.Card {
        guard let goalFilter, let parent = scope.parentLinks[card.id],
              !goalFilter.authorized.contains(parent) else { return card }
        var copy = card
        copy.parent = nil
        return copy
    }

    func siblings(of id: UUID, in lane: Lane) -> [UUID] {
        lane.peers[parents[id]] ?? []
    }

    func ancestors(of id: UUID, in lane: TaskBoardLane?) -> Set<UUID> {
        if let lane {
            return lanes.first { $0.id == lane }?.outline.ancestors(of: id) ?? []
        }
        return completedOutline.ancestors(of: id)
    }

    func checkBinding(_ id: UUID, lane: TaskBoardLane, snapshot: TaskBoardArchive.Snapshot, version: UUID) throws {
        guard externalVersion == version, state == snapshot.state, displayed.contains(id), location[id] == lane
        else { throw TaskBoardPolicy.stale }
    }

    func moving(_ id: UUID, to lane: TaskBoardLane, before anchor: UUID?, onGroup: UUID? = nil) throws -> TaskBoardState {
        guard displaySort == .manual else { throw TaskBoardPolicy.stale }
        return try relocate(id, to: lane, before: anchor, onGroup: onGroup)
    }

    func placingCreated(_ id: UUID, in lane: TaskBoardLane) throws -> TaskBoardState {
        if location[id] == lane {
            _ = try destination(for: id, lane: lane)
            return state
        }
        return try relocate(id, to: lane, before: nil)
    }

    private func relocate(_ id: UUID, to lane: TaskBoardLane, before anchor: UUID?, onGroup: UUID? = nil) throws -> TaskBoardState {
        let target = try destination(for: id, lane: lane)
        guard anchor != id, anchor.map(target.shown.contains) ?? true,
              let index = state.columns.firstIndex(where: { $0.id == lane }) else { throw TaskBoardPolicy.stale }
        let sameLane = location[id] == lane
        if let onGroup {
            guard anchor == nil, target.outline.rows.contains(where: { $0.id == onGroup && $0.title != nil })
            else { throw TaskBoardPolicy.stale }
            // A header never means "move to the end" in the current lane.
            if sameLane {
                guard parents[id] == onGroup else { throw TaskBoardPolicy.differentParent }
                return state
            }
        }
        let peers = siblings(of: id, in: target)
        // Reorder siblings in their own slots. Moving A1 below A2 in an
        // interleaved [A1, B1, A2] must not move the entire B group first.
        let grouped = sameLane && target.hasGroups
        if grouped, let anchor, parents[id] != parents[anchor] { throw TaskBoardPolicy.differentParent }
        let reference = grouped ? peers : target.all
        var ordered = reference.filter { $0 != id }
        let before = !sameLane && anchor.map({ parents[$0] != parents[id] }) == true ? nil : anchor
        let offset = before.flatMap { ordered.firstIndex(of: $0) } ?? ordered.endIndex
        ordered.insert(id, at: offset)
        guard ordered != reference else { return state }

        // Pin only the dragged execution on a cross-column move. An implicit
        // neighbour may have changed status since its last saved sort order.
        let members = Set(target.all).union([id])
        var pinned = Set<UUID>()
        var result = state
        for i in result.columns.indices {
            let original = state.columns[i]
            pinned.formUnion(Set(original.positions).subtracting(original.followsStatus ?? []))
            if i != index {
                result.columns[i].positions.removeAll(where: members.contains)
                result.columns[i].followsStatus?.removeAll(where: members.contains)
            }
        }
        if location[id] != lane { pinned.insert(id) }
        var positions = target.column.positions.filter { grouped || $0 != id }
        let existing = Set(positions)
        positions.append(contentsOf: target.all.filter { (grouped || $0 != id) && !existing.contains($0) })
        if grouped {
            let peers = Set(peers)
            var replacements = ordered.makeIterator()
            for index in positions.indices where peers.contains(positions[index]) {
                guard let next = replacements.next() else { throw TaskBoardPolicy.stale }
                positions[index] = next
            }
            guard replacements.next() == nil else { throw TaskBoardPolicy.stale }
        } else {
            let insertion = before.flatMap { positions.firstIndex(of: $0) } ?? positions.endIndex
            positions.insert(id, at: insertion)
        }
        result.columns[index].positions = positions
        result.columns[index].followsStatus = positions.filter { !pinned.contains($0) }
        result = result.retaining(retained)
        try result.validate()
        return result
    }

    func restoringAutomatic(_ id: UUID) throws -> TaskBoardState {
        guard let lane = automaticTargets[id] else { throw TaskBoardPolicy.stale }
        _ = try destination(for: id, lane: lane)
        guard let from = location[id],
              let index = state.columns.firstIndex(where: { $0.id == from }) else { throw TaskBoardPolicy.stale }
        var result = state
        if from == lane {
            // Keep the user's sort order while following future changes.
            var automatic = result.columns[index].followsStatus ?? []
            automatic.append(id)
            result.columns[index].followsStatus = automatic
        } else {
            result.columns[index].positions.removeAll { $0 == id }
        }
        try result.validate()
        PlanArchivePolicy.log.debug("Automatic board placement prepared, changed lane=\(from != lane, privacy: .public)")
        return result
    }

    func destination(for id: UUID, lane: TaskBoardLane) throws -> Lane {
        guard displayed.contains(id), let from = location[id],
              let target = lanes.first(where: { $0.id == lane }) else { throw TaskBoardPolicy.stale }
        guard from == lane || !target.full else {
            throw Problem("目标列已达在制上限，请先移出任务或调整列设置。")
        }
        return target
    }
}
