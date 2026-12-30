import Foundation
import IsleCore

/// Immutable, already-authorized input used by the settings preview. Building a
/// preview only projects this snapshot and never reads or writes an external
/// source.
struct PlanQuadrantRulePreviewContext: Sendable {
    let items: [PlanItem]
    let preferences: PlanPreferences
    let catalog: OmniCatalog?
    let dependencies: [PlanDependency]
    let filter: PlanFilter
    let query: String
    let today: Date
    let omniEnabled: Bool
    let projectDisplay: PlanProjectDisplay
    let period: TaskBoardPeriod?

    init(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?, dependencies: [PlanDependency],
         filter: PlanFilter, query: String, today: Date, omniEnabled: Bool,
         projectDisplay: PlanProjectDisplay, period: TaskBoardPeriod?) {
        self.items = items
        self.preferences = preferences
        self.catalog = catalog
        self.dependencies = dependencies
        self.filter = filter
        self.query = query
        self.today = today
        self.omniEnabled = omniEnabled
        self.projectDisplay = projectDisplay
        self.period = period
    }
}

struct PlanQuadrantRulePreview: Equatable, Sendable {
    let counts: [PlanQuadrant: Int]
    let unassigned: Int
    let isValid: Bool

    static let empty = Self(counts: [:], unassigned: .zero, isValid: false)

    func count(for quadrant: PlanQuadrant) -> Int { counts[quadrant, default: .zero] }

    /// Rebuilds the same projection used by the plan page so draft bindings,
    /// parent inheritance, date filters and completion filters share one source
    /// of truth. The returned counts are display-only.
    static func build(context: PlanQuadrantRulePreviewContext, config: PlanQuadrantConfig) -> Self {
        guard (try? config.validate()) != nil else { return .empty }
        do {
            let projection = try PlanQuadrantProjection.build(
                items: context.items, preferences: context.preferences, filter: context.filter,
                catalog: context.catalog, dependencies: context.dependencies, config: config,
                query: context.query, today: context.today, omniEnabled: context.omniEnabled,
                projectDisplay: context.projectDisplay, period: context.period)
            var counts = [PlanQuadrant: Int]()
            for quadrant in PlanQuadrant.allCases {
                counts[quadrant] = projection.buckets[quadrant]?.count ?? .zero
            }
            return Self(counts: counts, unassigned: projection.unassigned.count, isValid: true)
        } catch is CancellationError {
            return .empty
        } catch {
            PlanWorkflow.log.error("Quadrant rule preview projection failed")
            return .empty
        }
    }
}
