import Foundation
import IslePlanning

/// An overview request also owns the visible domain and the current cycle
/// clock. It uses the same authorization and instance rules as week review.
struct GoalOverviewSnapshot: Sendable {
    struct Key: Equatable, Sendable {
        let week: GoalWeekReadout.Key
        let domain: String?
        let clockRevision: UUID
    }

    let key: Key
    let readout: GoalWeekReadout

    static func load(key: Key, cycle: GoalCycle, document: GoalArchiveDocument,
                     items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                     now: Date) async throws -> Self {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try GoalWeekReadout(key: key.week, cycle: cycle, document: document,
                                       items: items, preferences: preferences, catalog: catalog,
                                       now: now, detailed: true)
        }
        let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                           onCancel: { worker.cancel() })
        try Task.checkCancellation()
        return Self(key: key, readout: value)
    }
}
