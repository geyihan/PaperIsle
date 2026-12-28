import Foundation
import IsleCore

struct GanttDependencyEdge: Equatable, Hashable, Sendable, Identifiable {
    enum Origin: String, Codable, Sendable {
        case explicit
        case omniSequential
    }

    let id: String
    let predecessorID: UUID
    let successorID: UUID
    let origin: Origin
    var explicitID: UUID? = nil
}

/// Only dates cross a parent boundary. A local midnight deadline is a civil day;
/// a synced OmniFocus timestamp keeps its exact instant.
struct GanttDateBounds: Equatable, Sendable {
    static let tooEarly = Problem("所选日期或时刻早于任务、上级或项目的延后时间。")
    static let invalidClock = Problem("原计划时刻在新日期不存在或有歧义，请先核对时刻。")
    var deferred: Date?
    var inheritedDue: Date?

    struct Index {
        let items: [UUID:PlanItem]
        let catalog: OmniCatalog?
        private var remote = [String:UUID]()
        private var projects = [String:OmniCatalog.Project]()

        init(items: [UUID:PlanItem], catalog: OmniCatalog?) {
            self.items = items
            self.catalog = catalog
            for item in items.values where !item.missing && item.origin == .omniFocus {
                if let key = item.remoteID { remote[key] = item.id }
            }
            for project in catalog?.projects ?? [] { projects[project.id] = project }
        }

        func resolve(_ item: PlanItem) throws -> GanttDateBounds {
            var result = GanttDateBounds()
            var current: PlanItem? = item
            var seen = Set<UUID>()
            if item.origin == .omniFocus, let key = item.project?.id, let project = projects[key] {
                result.deferred = project.deferDate
                result.inheritedDue = project.dueDate
            }
            while let node = current {
                guard seen.insert(node.id).inserted, seen.count <= PlanPolicy.maxDepth + 1 else {
                    throw PlanPolicy.invalid
                }
                if node.id != item.id {
                    if item.origin == .local { result.inheritedDue = result.deadline(node.due) }
                    else { result.inherit(node.due) }
                }
                if node.origin == .omniFocus, let key = node.remoteID {
                    let meta = catalog?.taskMeta?[key]
                    if let meta {
                        try meta.validate()
                        result.deferred = [result.deferred, meta.deferDate, meta.effectiveDeferDate].compactMap { $0 }.max()
                        if node.id != item.id || meta.effectiveDueDate != item.due {
                            result.inherit(meta.effectiveDueDate)
                        }
                    }
                    guard let parent = catalog?.parents[key] else { break }
                    guard let id = remote[parent], let next = items[id] else { throw PlanPolicy.invalid }
                    current = next
                } else {
                    guard let parent = node.localParentID else { break }
                    guard let next = items[parent], next.origin == .local else { throw PlanPolicy.invalid }
                    current = next
                }
            }
            try PlanPolicy.validateDate(result.deferred)
            try PlanPolicy.validateDate(result.inheritedDue)
            return result
        }
    }

    private mutating func inherit(_ due: Date?) {
        if let due { inheritedDue = min(inheritedDue ?? due, due) }
    }

    func deadline(_ own: Date?) -> Date? {
        guard let own, let inheritedDue else { return own ?? inheritedDue }
        let calendar = PlanPolicy.calendar
        if calendar.isDate(own, inSameDayAs: inheritedDue),
           min(own, inheritedDue) == calendar.startOfDay(for: own) {
            return max(own, inheritedDue)
        }
        return min(own, inheritedDue)
    }

    func validate(day: Date, clock: PlanClock?, due: Date?, zone: TimeZone, exact: Date? = nil) throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        var instant = exact
        if instant == nil, let clock {
            guard let time = clock.exactDate(on: day, in: zone) else { throw Self.invalidClock }
            instant = time
        }
        if let deferred, day < calendar.startOfDay(for: deferred) || (instant.map { $0 < deferred } ?? false) {
            throw Self.tooEarly
        }
        if let limit = deadline(due) {
            if day > limit { throw PlanDeadline.exceeded }
            if let instant, instant > limit, exact != nil || limit != calendar.startOfDay(for: limit) {
                throw PlanDeadline.exceeded
            }
            if let exact, let earliest = [due, inheritedDue].compactMap({ $0 }).min(), exact > earliest {
                throw PlanDeadline.exceeded
            }
        }
    }
}

struct CascadeImpact: Identifiable, Equatable, Sendable {
    var id: UUID { item.id }
    let item: PlanItem
    let originalStart: Date
    let suggestedStart: Date
    let deltaDays: Int
    let dueConflict: Bool
    let isRemote: Bool
    var deferredUntil: Date?
    var deadline: Date?
    var dependsOnSkipped = false
    var applicable: Bool {
        item.scheduleParts == nil && !item.hasSchedulePin && !isRemote && !dueConflict && !dependsOnSkipped &&
            item.moves.count < PlanPolicy.maxMoves
    }
}

struct CascadePreview: Equatable, Sendable {
    let impacts: [CascadeImpact]
    var blocked = false
    static let unavailable = Self(impacts: [], blocked: true)
    var hasLocalSafeImpacts: Bool { impacts.contains(where: \.applicable) }
    var localChanges: [(PlanItem, Date)] {
        impacts.compactMap { $0.applicable ? ($0.item, $0.suggestedStart) : nil }
    }
    var hasRemoteImpacts: Bool { impacts.contains(where: \.isRemote) }
}

/// Unified dependency graph combining explicit local dependencies and read-only
/// OmniFocus sequential project / action-group chains.
struct GanttDependencyGraph: Equatable, Sendable {
    let edges: [GanttDependencyEdge]
    let incoming: [UUID: [GanttDependencyEdge]]
    let outgoing: [UUID: [GanttDependencyEdge]]

    init(items: [PlanItem], catalog: OmniCatalog?, explicit: [PlanDependency], includeSequential: Bool = true) {
        var combined = [GanttDependencyEdge]()
        var seenPairs = Set<String>()

        var activeByID = [UUID: PlanItem]()
        var activeByRemote = [String: PlanItem]()
        for item in items where !item.missing && item.status.countsAsWork {
            activeByID[item.id] = item
            if let remoteID = item.remoteID { activeByRemote[remoteID] = item }
        }

        // 1. Explicit user-defined dependencies
        for dep in explicit {
            guard activeByID[dep.predecessorID] != nil, activeByID[dep.successorID] != nil,
                  dep.predecessorID != dep.successorID else { continue }
            let pairKey = "\(dep.predecessorID.uuidString)->\(dep.successorID.uuidString)"
            if seenPairs.insert(pairKey).inserted {
                combined.append(GanttDependencyEdge(
                    id: "explicit-\(dep.id.uuidString)",
                    predecessorID: dep.predecessorID,
                    successorID: dep.successorID,
                    origin: .explicit, explicitID: dep.id
                ))
            }
        }

        // 2. Derived OmniFocus sequential chains (projects with sequential == true and sequential action groups).
        if includeSequential, let catalog {
            let sequentialProjects = Set(catalog.projects.compactMap { $0.sequential == true ? $0.id : nil })
            let sequentialGroups = Set((catalog.taskMeta ?? [:]).compactMap { $0.value.sequential ? $0.key : nil })

            var topByProject = [String: [UUID]]()
            var childrenByGroup = [String: [UUID]]()

            for remoteID in catalog.taskIDs {
                guard let item = activeByRemote[remoteID] else { continue }
                if let parentRemote = catalog.parents[remoteID] {
                    if sequentialGroups.contains(parentRemote) {
                        childrenByGroup[parentRemote, default: []].append(item.id)
                    }
                } else if let projectID = item.project?.id, sequentialProjects.contains(projectID) {
                    topByProject[projectID, default: []].append(item.id)
                }
            }

            func appendChain(_ chain: [UUID], tag: String) {
                guard chain.count >= 2 else { return }
                for index in 0..<(chain.count - 1) {
                    let from = chain[index], to = chain[index + 1]
                    guard from != to else { continue }
                    let pairKey = "\(from.uuidString)->\(to.uuidString)"
                    if seenPairs.insert(pairKey).inserted {
                        combined.append(GanttDependencyEdge(
                            id: "seq-\(tag)-\(index)",
                            predecessorID: from,
                            successorID: to,
                            origin: .omniSequential
                        ))
                    }
                }
            }

            for (projID, chain) in topByProject { appendChain(chain, tag: "p-\(projID)") }
            for (groupID, chain) in childrenByGroup { appendChain(chain, tag: "g-\(groupID)") }
        }

        var inc = [UUID: [GanttDependencyEdge]]()
        var out = [UUID: [GanttDependencyEdge]]()
        for edge in combined {
            out[edge.predecessorID, default: []].append(edge)
            inc[edge.successorID, default: []].append(edge)
        }
        self.edges = combined
        self.incoming = inc
        self.outgoing = out
    }

    func hiddenPredecessorCount(for id: UUID, visibleIDs: Set<UUID>) -> Int {
        (incoming[id] ?? []).filter { !visibleIDs.contains($0.predecessorID) }.count
    }

    // The explicit DAG can become cyclic when a sequential OmniFocus project is refreshed.
    // Compute a full ordering before proposing any changes; partial schedules are unsafe.
    func orderedNodes() -> [UUID]? {
        var degrees = incoming.mapValues(\.count)
        var ordered = outgoing.keys.filter { degrees[$0] == nil }
        var head = ordered.startIndex
        while head < ordered.count {
            let node = ordered[head]
            head += 1
            for link in outgoing[node] ?? [] {
                let next = link.successorID
                guard let count = degrees[next] else { return nil }
                if count == 1 {
                    degrees.removeValue(forKey: next)
                    ordered.append(next)
                } else {
                    degrees[next] = count - 1
                }
            }
        }
        return degrees.isEmpty ? ordered : nil
    }

    var hasCycle: Bool { orderedNodes() == nil }

    /// Propagate minimum downstream push dates along outgoing edges when `sourceID`
    /// is moved or resized to finish on `newEstimatedEnd`. Never mutates data directly.
    func cascadePreview(
        from sourceID: UUID,
        newEstimatedEnd: Date,
        items: [PlanItem],
        catalog: OmniCatalog?,
        settings: PlanCapacitySettings,
        calendar: Calendar = PlanPolicy.calendar,
        lags: [UUID:Int] = [:],
        allowed: Set<UUID>? = nil
    ) -> CascadePreview {
        guard let order = orderedNodes(), (try? PlanPolicy.validateDate(newEstimatedEnd)) != nil,
              allowed?.contains(sourceID) != false, items.count <= PlanPolicy.maxItems,
              lags.values.allSatisfy(GanttLagPolicy.days.contains),
              Set(lags.keys).isSubset(of: Set(edges.compactMap(\.explicitID))) else { return .unavailable }
        var byID = [UUID:PlanItem]()
        for item in items {
            guard byID.updateValue(item, forKey: item.id) == nil else { return .unavailable }
        }
        guard byID[sourceID] != nil else { return .unavailable }
        let parents = Set(items.compactMap(\.localParentID))
        let limits = GanttDateBounds.Index(items: byID, catalog: catalog)
        var effectiveEnd = [sourceID:calendar.startOfDay(for: newEstimatedEnd)]
        var skipped = Set<UUID>(), impacts = [CascadeImpact]()
        for id in order {
            guard !Task.isCancelled else { return .unavailable }
            guard id != sourceID, let links = incoming[id],
                  links.contains(where: { effectiveEnd[$0.predecessorID] != nil }) else { continue }
            guard let item = byID[id], !item.missing else { return .unavailable }
            guard item.status == .todo || item.status == .doing else { continue }
            guard allowed?.contains(id) != false, let planned = item.planned else { return .unavailable }
            let original = calendar.startOfDay(for: planned)
            var earliest = original, dependsOnSkipped = false
            // An unchanged predecessor on another branch may impose a later
            // floor. Resolve every incoming edge before propagating this node.
            for link in links {
                let prior = link.predecessorID
                guard allowed?.contains(prior) != false, let predecessor = byID[prior],
                      !predecessor.missing else { return .unavailable }
                let end: Date
                if let proposed = effectiveEnd[prior] {
                    end = proposed
                } else if predecessor.status == .done {
                    guard let actual = predecessor.completed else { return .unavailable }
                    end = calendar.startOfDay(for: actual)
                } else if let span = GanttScheduleSpan.resolve(for: predecessor, planned: predecessor.planned,
                    catalog: catalog, settings: settings, calendar: calendar) {
                    end = span.estimatedEnd
                } else { return .unavailable }
                let lag = link.explicitID.flatMap { lags[$0] } ?? .zero
                guard let floor = GanttLagPolicy.earliest(after: end, days: lag, calendar: calendar) else {
                    return .unavailable
                }
                earliest = max(earliest, floor)
                if skipped.contains(prior) { dependsOnSkipped = true }
            }
            guard let bounds = try? limits.resolve(item) else { return .unavailable }
            if let deferred = bounds.deferred {
                earliest = max(earliest, calendar.startOfDay(for: deferred))
                if let clock = item.plannedClock {
                    guard let time = clock.exactDate(on: earliest, in: calendar.timeZone) else { return .unavailable }
                    if time < deferred {
                        guard let next = GanttLagPolicy.earliest(after: earliest, days: .zero, calendar: calendar)
                        else { return .unavailable }
                        earliest = next
                    }
                }
            }
            guard earliest > original else { continue }
            if let clock = item.plannedClock, clock.exactDate(on: earliest, in: calendar.timeZone) == nil {
                return .unavailable
            }
            guard let span = GanttScheduleSpan.resolve(for: item, planned: earliest, catalog: catalog,
                                                       settings: settings, calendar: calendar),
                  (try? PlanPolicy.validateDate(span.estimatedEnd)) != nil,
                  let delta = calendar.dateComponents([.day], from: original, to: earliest).day, delta > .zero
            else { return .unavailable }
            effectiveEnd[id] = span.estimatedEnd
            let limit = bounds.deadline(item.due)
            let clockConflict = (try? bounds.validate(day: earliest, clock: item.plannedClock, due: item.due,
                                                     zone: calendar.timeZone)) == nil
            let impact = CascadeImpact(item: item, originalStart: original, suggestedStart: earliest, deltaDays: delta,
                dueConflict: clockConflict || PlanDeadline.conflicts(day: span.estimatedEnd, due: limit),
                isRemote: item.origin == .omniFocus, deferredUntil: bounds.deferred, deadline: limit,
                dependsOnSkipped: dependsOnSkipped || parents.contains(id))
            if !impact.applicable { skipped.insert(id) }
            impacts.append(impact)
        }
        impacts.sort {
            if $0.suggestedStart != $1.suggestedStart { return $0.suggestedStart < $1.suggestedStart }
            let order = $0.item.title.localizedStandardCompare($1.item.title)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        return CascadePreview(impacts: impacts)
    }
}

/// One frozen input for both the sheet and the local batch. A lag change
/// does not advance the plan generation, so both revisions are required.
struct GanttCascadePlan: Sendable {
    struct Input: Equatable, Sendable {
        let scope: GanttDependencyChoices.Input
        let projects: Set<String>
        let zone: TimeZone
        let end: Date
    }

    let input: Input
    let source: PlanItem
    let lags: GanttLagArchive.Snapshot
    let preview: CascadePreview
    // Keep the original copy-on-write values. A partial graph must not pass
    // solely because its caller supplied the current plan generation.
    private let items: [PlanItem]
    private let dependencies: [PlanDependency]
    private let catalog: OmniCatalog?
    private let preferences: PlanPreferences

    init(input: Input, source: PlanItem, items: [PlanItem], catalog: OmniCatalog?,
         preferences: PlanPreferences, dependencies: [PlanDependency], home: URL) throws {
        try Task.checkCancellation()
        let directory = input.scope.enabled ? catalog : nil
        let snapshot = try GanttLagArchive(home: home).read(version: input.scope.version,
                                                            items: items, dependencies: dependencies)
        let rows = try GanttDependencyChoices.scopedRows(input.scope, items: items, catalog: directory,
                                                        preferences: preferences)
        let allowed = Set(rows.lazy.filter {
            input.projects.isEmpty || input.projects.contains(GanttProjection.projectKey(for: $0))
        }.map(\.id))
        guard rows.contains(source), allowed.contains(source.id), input.zone == .current else {
            throw PlanWorkScope.stale
        }
        let graph = GanttDependencyGraph(items: items, catalog: directory, explicit: dependencies)
        preview = graph.cascadePreview(from: source.id, newEstimatedEnd: input.end, items: items,
            catalog: directory, settings: preferences.effectiveCapacity, lags: snapshot.days, allowed: allowed)
        self.input = input
        self.source = source
        self.lags = snapshot
        self.items = items
        self.dependencies = dependencies
        self.catalog = directory
        self.preferences = preferences
    }

    @MainActor func verify(_ changes: [(PlanItem, Date)], original: PlanItem, updated: PlanItem,
                           version: UUID, store: PlanStore) throws {
        try store.checkRevision(version)
        guard !preview.blocked, input.scope.version == version, original == source,
              items == store.items, dependencies == store.dependencies, preferences == store.preferences,
              catalog == (input.scope.enabled ? store.catalog : nil),
              input.zone == .current,
              let span = GanttScheduleSpan.resolve(for: updated, planned: updated.planned,
                catalog: input.scope.enabled ? store.catalog : nil, settings: store.preferences.effectiveCapacity),
              span.estimatedEnd == input.end else { throw PlanArchivePolicy.stale }
        let expected = preview.localChanges
        guard !expected.isEmpty, changes.count == expected.count,
              changes.elementsEqual(expected, by: { $0.0 == $1.0 && $0.1 == $1.1 }) else {
            throw PlanArchivePolicy.stale
        }
        try GanttLagArchive(home: store.reportHome).check(lags)
    }
}
