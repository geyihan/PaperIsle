import Foundation
import IsleCore
import OSLog

/// One entry per installed store generation. A non-suspending actor turn shares
/// the work of concurrent readers without tying their cancellation together.
/// The graph contributes only intrinsic deadlines and hierarchy. Each view
/// evaluates live task status, clocks and filters with its own current inputs.
actor PlanDerivedCache {
    enum Surface: String, Sendable { case calendar, taskBoard, quadrants, lanes, gantt }

    private struct Key: Equatable, Sendable {
        let generation: UUID
        let enabled: Bool
        let catalog: OmniCatalog?
        let items: [PlanItem]
        let dependencies: [PlanDependency]
        let preferences: PlanPreferences
        let zone: TimeZone
        let day: Date
    }

    private struct Entry {
        let key: Key
        let snapshot: PlanDerivedSnapshot
    }

    private var entry: Entry?
    private(set) var builds = Int.zero
    private(set) var consumers = Set<Surface>()

    func snapshot(
        items: [PlanItem],
        catalog: OmniCatalog?,
        preferences: PlanPreferences,
        dependencies: [PlanDependency],
        generation: UUID,
        enabled: Bool,
        now: Date,
        zone: TimeZone = .current,
        surface: Surface? = nil
    ) throws -> PlanDerivedSnapshot? {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        guard zone == TimeZone.current else { throw PlanArchivePolicy.stale }
        guard items.count <= PlanPolicy.maxItems,
              dependencies.count <= PlanDependencyValidator.maxDependencies else { throw PlanArchivePolicy.full }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let day = calendar.startOfDay(for: now)
        let effective = enabled ? catalog : nil
        let key = Key(
            generation: generation,
            enabled: enabled,
            catalog: effective,
            items: items,
            dependencies: dependencies,
            preferences: preferences,
            zone: zone,
            day: day
        )
        if let entry, entry.key == key {
            try Task.checkCancellation()
            guard TimeZone.current == zone else { throw PlanArchivePolicy.stale }
            if let surface, consumers.insert(surface).inserted {
                PlanArchivePolicy.log.debug("Derived snapshot reused for \(surface.rawValue, privacy: .public)")
            }
            return entry.snapshot
        }
        // Preserve the existing quadrant fallback when no catalog can resolve
        // the scope. Do not hand it a snapshot from a previously visible one.
        guard try !preferences.workScope.resolve(catalog: effective).unavailable else {
            entry = nil
            consumers.removeAll(keepingCapacity: true)
            return nil
        }
        let snapshot = try PlanDerivedSnapshot(
            items: items,
            catalog: effective,
            preferences: preferences,
            dependencies: dependencies,
            now: now,
            generation: generation
        )
        try Task.checkCancellation()
        guard TimeZone.current == zone else {
            throw PlanArchivePolicy.stale
        }
        entry = Entry(key: key, snapshot: snapshot)
        builds += 1
        consumers.removeAll(keepingCapacity: true)
        if let surface { consumers.insert(surface) }
        PlanArchivePolicy.log.debug("Derived snapshot built count=\(items.count, privacy: .public)")
        return snapshot
    }
}
