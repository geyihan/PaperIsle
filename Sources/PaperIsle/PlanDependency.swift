import Foundation
import IsleCore

struct PlanDependency: Identifiable, Codable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case finishToStart
    }

    let id: UUID
    let predecessorID: UUID
    let successorID: UUID
    var kind: Kind
    var lagDays: Int

    init(id: UUID = UUID(), predecessorID: UUID, successorID: UUID,
         kind: Kind = .finishToStart, lagDays: Int = .zero) {
        self.id = id
        self.predecessorID = predecessorID
        self.successorID = successorID
        self.kind = kind
        self.lagDays = lagDays
    }
}

enum PlanDependencyValidator {
    static let maxDependencies = 10_000
    static let full = Problem("任务依赖关系已达 \(maxDependencies) 条上限。")
    static let invalid = Problem("任务依赖关系无效、重复或指向不存在、已取消或失联的任务。")
    static let cycle = Problem("任务依赖不能形成闭环，请检查前置与后置关系。")

    private struct Edge: Hashable {
        let from: UUID
        let to: UUID
    }

    static func validate(_ dependencies: [PlanDependency], items: [PlanItem]) throws {
        try Task.checkCancellation()
        guard dependencies.count <= maxDependencies else { throw full }
        guard !dependencies.isEmpty else { return }

        var active = Set<UUID>()
        active.reserveCapacity(items.count)
        for item in items where !item.missing && item.status.countsAsWork {
            active.insert(item.id)
        }

        var seenIDs = Set<UUID>()
        var seenEdges = Set<Edge>()
        var outgoing = [UUID: [UUID]]()
        var inDegree = [UUID: Int]()
        var nodes = Set<UUID>()

        for dep in dependencies {
            try Task.checkCancellation()
            guard dep.lagDays == .zero,
                  dep.predecessorID != dep.successorID,
                  seenIDs.insert(dep.id).inserted,
                  active.contains(dep.predecessorID),
                  active.contains(dep.successorID),
                  seenEdges.insert(Edge(from: dep.predecessorID, to: dep.successorID)).inserted else {
                throw invalid
            }
            nodes.insert(dep.predecessorID)
            nodes.insert(dep.successorID)
            outgoing[dep.predecessorID, default: []].append(dep.successorID)
            inDegree[dep.successorID, default: .zero] += 1
            if inDegree[dep.predecessorID] == nil { inDegree[dep.predecessorID] = .zero }
        }

        // Kahn's algorithm verifies the entire explicit dependency graph is a DAG.
        var queue = Array(nodes.filter { (inDegree[$0] ?? .zero) == .zero })
        var head = Int.zero
        var visited = Int.zero
        while head < queue.count {
            try Task.checkCancellation()
            let current = queue[head]
            head += 1
            visited += 1
            for next in outgoing[current] ?? [] {
                let remaining = (inDegree[next] ?? .zero) - 1
                inDegree[next] = remaining
                if remaining == .zero { queue.append(next) }
            }
        }
        guard visited == nodes.count else { throw cycle }
    }

    static func affected(by removedIDs: Set<UUID>, in dependencies: [PlanDependency]) -> [PlanDependency] {
        guard !removedIDs.isEmpty, !dependencies.isEmpty else { return [] }
        return dependencies.filter { removedIDs.contains($0.predecessorID) || removedIDs.contains($0.successorID) }
    }

    static func pruning(removedIDs: Set<UUID>, from dependencies: [PlanDependency]) -> [PlanDependency] {
        guard !removedIDs.isEmpty, !dependencies.isEmpty else { return dependencies }
        return dependencies.filter { !removedIDs.contains($0.predecessorID) && !removedIDs.contains($0.successorID) }
    }
}
