import Foundation
import IsleCore
import OSLog

enum GanttLagPolicy: LocalArchivePolicy {
    static let file = "dependency-lags.json"
    static let schema = 1
    static let maxBytes = 4 * 1_024 * 1_024
    static let days = Int.zero...PlanCapacitySettings.durationDaysRange.upperBound
    static let followingDay = 1
    static let reason = "按已确认的前置依赖顺延"

    static func earliest(after end: Date, days lag: Int, calendar: Calendar) -> Date? {
        guard days.contains(lag), (try? PlanPolicy.validateDate(end)) != nil,
              let next = calendar.date(byAdding: .day, value: followingDay + lag, to: calendar.startOfDay(for: end)),
              (try? PlanPolicy.validateDate(next)) != nil else { return nil }
        return calendar.startOfDay(for: next)
    }
    static let invalid = Problem("间隔应在 \(days.lowerBound) 至 \(days.upperBound) 个自然日之间。")
    static let stale = Problem("依赖、执行实例或间隔已变化，请重新打开核对。")
    static let unavailable = Problem("无法读取或保存本机依赖间隔。已保留原文件，请检查文件、权限和磁盘空间。")
}

/// Only explicitly linked executions can have a lag. The main plan continues
/// to store zero so a previous version can open the same plan safely.
struct GanttLagArchive: Sendable {
    typealias Policy = GanttLagPolicy
    private typealias File = LocalArchiveFile<Policy>

    struct Binding: Codable, Equatable, Sendable {
        let edge: UUID
        let from: UUID
        let to: UUID
        let predecessor: UUID
        let successor: UUID
    }
    struct Record: Codable, Sendable {
        let binding: Binding
        let days: Int
    }
    struct Archive: Codable, Sendable {
        let schema: Int
        let revision: UUID
        let entries: [Record]
    }
    struct Snapshot: Equatable, Sendable {
        let version: UUID
        let days: [UUID:Int]
        fileprivate let bindings: [UUID:Binding]
        fileprivate let baseline: Data?
        var hasFile: Bool { baseline != nil }
        fileprivate let home: URL
    }

    let home: URL

    private static func bindings(_ dependencies: [PlanDependency], items: [PlanItem]) throws -> [UUID:Binding] {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try PlanDependencyValidator.validate(dependencies, items: items)
        guard !dependencies.isEmpty else { return [:] }
        var identities = [UUID:UUID](), seen = Set<UUID>()
        for item in items {
            guard identities.updateValue(item.reviewIdentity, forKey: item.id) == nil,
                  seen.insert(item.reviewIdentity).inserted else { throw PlanArchivePolicy.invalidSync }
        }
        var result = [UUID:Binding]()
        for edge in dependencies {
            try Task.checkCancellation()
            guard let from = identities[edge.predecessorID], let to = identities[edge.successorID]
            else { throw PlanDependencyValidator.invalid }
            result[edge.id] = Binding(edge: edge.id, from: edge.predecessorID, to: edge.successorID,
                                      predecessor: from, successor: to)
        }
        return result
    }

    func read(version: UUID, items: [PlanItem], dependencies: [PlanDependency]) throws -> Snapshot {
        try Task.checkCancellation()
        let bindings = try Self.bindings(dependencies, items: items)
        do {
            let data = try File(home: home).read()
            var days = [UUID:Int]()
            if let data {
                let archive = try JSONDecoder().decode(Archive.self, from: data)
                guard archive.schema == Policy.schema,
                      archive.entries.count <= PlanDependencyValidator.maxDependencies else { throw Policy.unavailable }
                var seen = Set<UUID>()
                for entry in archive.entries {
                    try Task.checkCancellation()
                    let key = entry.binding
                    guard key.from != key.to, key.predecessor != key.successor,
                          seen.insert(key.edge).inserted, entry.days > .zero, Policy.days.contains(entry.days)
                    else { throw Policy.unavailable }
                    if bindings[key.edge] == key { days[key.edge] = entry.days }
                }
            }
            return Snapshot(version: version, days: days, bindings: bindings, baseline: data, home: home)
        } catch is CancellationError { throw CancellationError() }
        catch {
            PlanArchivePolicy.log.error("Dependency lag archive rejected")
            throw Policy.unavailable
        }
    }

    func check(_ snapshot: Snapshot) throws {
        guard snapshot.home == home, try File(home: home).read() == snapshot.baseline else { throw Policy.stale }
    }

    @MainActor func set(_ days: Int, edge: PlanDependency, replacing snapshot: Snapshot,
                        store: PlanStore) throws -> Snapshot {
        try Task.checkCancellation()
        guard Policy.days.contains(days) else { throw Policy.invalid }
        guard home == store.reportHome, snapshot.home == home else { throw Policy.stale }
        try store.checkRevision(snapshot.version)
        guard store.dependencies.contains(edge),
              try Self.bindings(store.dependencies, items: store.items) == snapshot.bindings,
              snapshot.bindings[edge.id] != nil else { throw Policy.stale }
        if snapshot.days[edge.id, default: .zero] == days {
            try check(snapshot)
            return snapshot
        }
        var updated = snapshot.days
        updated[edge.id] = days == .zero ? nil : days
        let entries = try store.dependencies.compactMap { link -> Record? in
            guard let value = updated[link.id] else { return nil }
            guard let binding = snapshot.bindings[link.id] else { throw Policy.stale }
            return Record(binding: binding, days: value)
        }
        let data = try JSONEncoder().encode(Archive(schema: Policy.schema, revision: UUID(), entries: entries))
        guard data.count <= Policy.maxBytes else { throw Policy.unavailable }
        let file = try File(home: home)
        try file.exclusively {
            try Task.checkCancellation()
            try store.checkRevision(snapshot.version)
            try file.replaceLocked(data, replacing: snapshot.baseline)
        }
        PlanArchivePolicy.log.info("Dependency lags saved, count \(entries.count, privacy: .public)")
        return Snapshot(version: snapshot.version, days: updated, bindings: snapshot.bindings, baseline: data, home: home)
    }
}
