import Foundation

/// One immutable result for both table and export, including the exact calendar and baseline selection.
struct GanttMetrics: Sendable {
    let baselines: [UUID: GanttBaselineMark]
    let graph: GanttDependencyGraph
    let paths: GanttCriticalPath?
    let lagSnapshot: GanttLagArchive.Snapshot?
    let loads: [GanttWorkloadModel.DayLoad]

    init(listing: GanttListing, projection: GanttProjection, items: [PlanItem], catalog: OmniCatalog?,
         dependencies: [PlanDependency], sequential: Bool, mode: GanttBaselineMode, weeks: [WeekSnapshot],
         capture: GanttBaselineCapture?, settings: PlanCapacitySettings, busy: [CalendarBusySpan],
         lags: GanttLagArchive.Snapshot? = nil) throws {
        try Task.checkCancellation()
        baselines = mode == .off ? [:] : GanttBaselineEngine.resolve(
            mode: mode, rows: projection.projects.flatMap(\.rows), weeks: weeks, capture: capture)
        try Task.checkCancellation()
        graph = GanttDependencyGraph(items: items, catalog: catalog, explicit: dependencies, includeSequential: sequential)
        try Task.checkCancellation()
        lagSnapshot = lags
        if let lags {
            paths = try GanttCriticalPath(listing: listing, graph: graph, lags: lags.days, catalog: catalog)
        } else { paths = nil }
        loads = GanttWorkloadModel.compute(listing: listing, catalog: catalog, settings: settings, busy: busy)
        try Task.checkCancellation()
    }
}
