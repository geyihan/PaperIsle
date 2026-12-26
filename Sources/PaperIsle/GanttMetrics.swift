import Foundation

/// One immutable result for both table and export, including the exact calendar and baseline selection.
struct GanttMetrics: Sendable {
    let baselines: [UUID: GanttBaselineMark]
    let graph: GanttDependencyGraph
    let loads: [GanttWorkloadModel.DayLoad]

    init(listing: GanttListing, projection: GanttProjection, items: [PlanItem], catalog: OmniCatalog?,
         dependencies: [PlanDependency], sequential: Bool, mode: GanttBaselineMode, weeks: [WeekSnapshot],
         capture: GanttBaselineCapture?, settings: PlanCapacitySettings, busy: [CalendarBusySpan]) throws {
        try Task.checkCancellation()
        baselines = mode == .off ? [:] : GanttBaselineEngine.resolve(
            mode: mode, rows: projection.projects.flatMap(\.rows), weeks: weeks, capture: capture)
        try Task.checkCancellation()
        graph = GanttDependencyGraph(items: items, catalog: catalog, explicit: dependencies, includeSequential: sequential)
        try Task.checkCancellation()
        loads = GanttWorkloadModel.compute(listing: listing, catalog: catalog, settings: settings, busy: busy)
        try Task.checkCancellation()
    }
}
