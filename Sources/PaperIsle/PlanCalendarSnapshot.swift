import Foundation
import IsleCore

struct PlanRequest: Equatable, Sendable {
    static let dayTimeline = "timeline"
    static let weekGrid = "grid"
    let version: UUID
    let restricted: Bool
    let filter: PlanFilter
    let omniEnabled: Bool
    let projectDisplay: PlanProjectDisplay
    let calendarEnabled: Bool
    let calendarRevision: UUID
    let zone: TimeZone
    let today: Date
    let timeline: Bool
    let backlog: WeekBacklogModel.Filter
}

/// Constructed once per request, on the same background worker as the validated projection.
/// No global cache: a new generation, scope, calendar revision or time zone invalidates the entire page.
struct PlanCalendarSnapshot: Sendable {
    let projection: PlanProjection
    let access: GanttMove.Access
    let calendar: CalendarBusyFeed.Result
    let timeline: [Date: DayTimelineSnapshot]
    let focus: [PlanItem]
    let carryover: [PlanItem]
    let urgent: [PlanItem]
    let backlog: [PlanItem]

    init(request: PlanRequest, items: [PlanItem], preferences: PlanPreferences, libraries: [UUID: String],
         catalog: OmniCatalog?, dependencies: [PlanDependency], calendar: CalendarBusyFeed.Result) throws {
        let filter = request.filter
        self.calendar = calendar
        let page = try PlanProjection.make(items: items, preferences: preferences, filter: filter, libraries: libraries,
                                           catalog: catalog, projectDisplay: request.projectDisplay,
                                           dependencies: dependencies, busy: calendar.spans)
        projection = page
        access = GanttMove.Access(catalog: catalog, items: items)
        var layouts = [Date: DayTimelineSnapshot]()
        if request.timeline && (filter.scope == .day || filter.scope == .week) {
            for day in page.days {
                try Task.checkCancellation()
                layouts[day.date] = DayTimelineLayout.build(date: day.date, items: day.items,
                    catalog: catalog, timeIndex: page.timeIndex,
                    settings: preferences.effectiveCapacity, busy: calendar.spans)
            }
        }
        timeline = layouts
        try Task.checkCancellation()
        if filter.scope == .week {
            let start = filter.interval.start
            focus = WeekFocusModel.resolved(for: start, preferences: preferences, items: items)
            backlog = try WeekBacklogModel.items(in: items, weekStart: start, today: request.today,
                filter: request.backlog, catalog: catalog, preferences: preferences,
                planFilter: filter, timeIndex: page.timeIndex)
        } else {
            focus = []
            backlog = []
        }
        carryover = filter.scope == .day ? try DayRoutineModel.carryover(in: items, today: filter.focus,
            catalog: catalog, preferences: preferences, filter: filter) : []
        urgent = filter.scope == .day && request.timeline ? try DayRoutineModel.morningSuggestions(
            in: items, today: filter.focus, catalog: catalog, preferences: preferences, filter: filter
        ).map(\.item) : []
    }

    func matching(_ query: String) -> [PlanItem] {
        let term = query.clean
        guard !term.isEmpty else { return backlog }
        return backlog.filter {
            $0.title.localizedCaseInsensitiveContains(term) ||
            $0.project?.fullName.localizedCaseInsensitiveContains(term) == true
        }
    }
}
