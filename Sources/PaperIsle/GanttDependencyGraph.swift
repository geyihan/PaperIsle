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
}

struct CascadeImpact: Identifiable, Equatable, Sendable {
    var id: UUID { item.id }
    let item: PlanItem
    let originalStart: Date
    let suggestedStart: Date
    let deltaDays: Int
    let dueConflict: Bool
    let isRemote: Bool
}

struct CascadePreview: Equatable, Sendable {
    let impacts: [CascadeImpact]
    var blocked = false
    static let unavailable = Self(impacts: [], blocked: true)
    var hasLocalSafeImpacts: Bool {
        impacts.contains { !$0.isRemote && !$0.dueConflict && $0.item.moves.count < PlanPolicy.maxMoves }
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
                    origin: .explicit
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
    private func orderedNodes() -> [UUID]? {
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
        calendar: Calendar = PlanPolicy.calendar
    ) -> CascadePreview {
        guard let order = orderedNodes(), (try? PlanPolicy.validateDate(newEstimatedEnd)) != nil else {
            return .unavailable
        }
        var byID = [UUID: PlanItem]()
        for item in items {
            guard byID.updateValue(item, forKey: item.id) == nil else { return .unavailable }
        }
        var effectiveEnd = [sourceID: calendar.startOfDay(for: newEstimatedEnd)]
        var proposedStart = [UUID: Date]()
        for current in order {
            guard let end = effectiveEnd[current], let successors = outgoing[current] else { continue }
            guard let earliest = calendar.date(byAdding: .day, value: 1, to: end) else { return .unavailable }
            for edge in successors {
                let id = edge.successorID
                guard let item = byID[id], !item.missing, item.status == .todo || item.status == .doing,
                      let start = proposedStart[id] ?? item.planned.map(calendar.startOfDay(for:)),
                      start < earliest else { continue }
                let duration = GanttScheduleSpan.durationDays(for: item, catalog: catalog,
                                                              dailyWorkMinutes: settings.dailyWorkMinutes)
                guard let finish = calendar.date(byAdding: .day, value: duration - 1, to: earliest),
                      (try? PlanPolicy.validateDate(earliest)) != nil,
                      (try? PlanPolicy.validateDate(finish)) != nil else { return .unavailable }
                proposedStart[id] = earliest
                effectiveEnd[id] = finish
            }
        }

        var impacts = [CascadeImpact]()
        for (id, suggested) in proposedStart {
            guard let item = byID[id], let original = item.planned else { continue }
            let origDay = calendar.startOfDay(for: original)
            let delta = calendar.dateComponents([.day], from: origDay, to: suggested).day ?? .zero
            guard delta > .zero else { continue }
            let dueConflict = PlanDeadline.conflicts(day: effectiveEnd[id] ?? suggested, due: item.due)
            impacts.append(CascadeImpact(
                item: item,
                originalStart: origDay,
                suggestedStart: suggested,
                deltaDays: delta,
                dueConflict: dueConflict,
                isRemote: item.origin == .omniFocus
            ))
        }
        impacts.sort {
            if $0.suggestedStart != $1.suggestedStart { return $0.suggestedStart < $1.suggestedStart }
            return $0.item.title.localizedStandardCompare($1.item.title) == .orderedAscending
        }
        return CascadePreview(impacts: impacts)
    }
}
