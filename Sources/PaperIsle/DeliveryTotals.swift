import Foundation

struct DeliveryTotals: Equatable, Sendable {
    private enum Constants {
        static let initialValue = 0
        static let unitIncrement = 1
        static let minimumMinutes = 0
    }

    let count: Int
    let completed: Int
    let undated: Int
    let pending: Int
    let overdue: Int
    let actualMinutes: Int
    let actualCount: Int
    let estimatedMinutes: Int
    let estimatedCount: Int
    let milestones: Int

    init(items: [PlanItem], catalog: OmniCatalog? = nil, settings: PlanCapacitySettings = .init(), now: Date) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        try settings.validate()
        guard items.count <= PlanPolicy.maxItems else {
            throw PlanPolicy.invalid
        }

        var seen: [UUID: PlanItem] = [:]
        seen.reserveCapacity(items.count)

        var count = Constants.initialValue
        var completed = Constants.initialValue
        var undated = Constants.initialValue
        var pending = Constants.initialValue
        var overdue = Constants.initialValue
        var actualMinutes = Constants.initialValue
        var actualCount = Constants.initialValue
        var estimatedMinutes = Constants.initialValue
        var estimatedCount = Constants.initialValue
        var milestones = Constants.initialValue

        for item in items {
            try Task.checkCancellation()
            try item.validate()

            let identity = item.reviewIdentity
            if let existing = seen[identity] {
                guard existing == item else {
                    throw PlanPolicy.invalid
                }
                continue
            }
            seen[identity] = item

            if item.missing || item.status == .cancelled {
                continue
            }

            count = try Self.adding(count, Constants.unitIncrement)

            if item.status == .done {
                if let completedDate = item.completed, completedDate <= now {
                    completed = try Self.adding(completed, Constants.unitIncrement)
                } else {
                    undated = try Self.adding(undated, Constants.unitIncrement)
                }
            } else {
                pending = try Self.adding(pending, Constants.unitIncrement)
                if let dueDate = item.due, dueDate < now {
                    overdue = try Self.adding(overdue, Constants.unitIncrement)
                }
            }

            if let actual = item.actualMinutes {
                guard actual >= Constants.minimumMinutes else {
                    throw PlanPolicy.invalid
                }
                actualMinutes = try Self.adding(actualMinutes, actual)
                actualCount = try Self.adding(actualCount, Constants.unitIncrement)
            }

            if let estimated = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) {
                guard PlanCapacitySettings.estimatedRange.contains(estimated) else {
                    throw PlanPolicy.invalid
                }
                estimatedMinutes = try Self.adding(estimatedMinutes, estimated)
                estimatedCount = try Self.adding(estimatedCount, Constants.unitIncrement)
            }

            if GanttScheduleSpan.isMilestone(item, settings: settings) {
                milestones = try Self.adding(milestones, Constants.unitIncrement)
            }
        }

        self.count = count
        self.completed = completed
        self.undated = undated
        self.pending = pending
        self.overdue = overdue
        self.actualMinutes = actualMinutes
        self.actualCount = actualCount
        self.estimatedMinutes = estimatedMinutes
        self.estimatedCount = estimatedCount
        self.milestones = milestones
    }

    private static func adding(_ lhs: Int, _ rhs: Int) throws -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else {
            throw PlanPolicy.invalid
        }
        return sum
    }
}
