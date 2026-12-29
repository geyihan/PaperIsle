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
    var onlyUnfinished = false
    var calendarSyncOrigins = Set<PlanOrigin>()
    var weekBreakdown: WeekPlanBreakdown? = nil

    var activeBreakdown: WeekPlanBreakdown? {
        filter.scope == .week && !onlyUnfinished ? weekBreakdown : nil
    }

    // Only list views host an InlineTaskRow. The weekly backlog has no dated row.
    var supportsInline: Bool { !timeline && filter.scope != .month && filter.scope != .review }
    func requiresDetailedCreation(on date: Date?) -> Bool {
        !supportsInline || (date == nil && filter.scope == .week)
    }
}

/// Constructed once per request, on the same background worker as the validated projection.
/// No global cache: a new generation, scope, calendar revision or time zone invalidates the entire page.
struct PlanCalendarSnapshot: Sendable {
    let projection: PlanProjection
    let visibleDays: [PlanDay]
    let visibleRows: [PlanItem]

    func keyboardRows(timelineIDs: Set<UUID>) -> [PlanItem] {
        timeline.isEmpty ? visibleRows : visibleRows.filter { timelineIDs.contains($0.id) }
    }
    let unfinishedCount: Int
    let weekConflicts: WeekConflictSummary
    let access: GanttMove.Access
    let calendarEligibility: CalendarTaskProjection.Eligibility?
    let calendar: CalendarBusyFeed.Result
    let timeline: [Date: DayTimelineSnapshot]
    let focus: [PlanItem]
    let focusRunningIDs: Set<UUID>
    let nextExecutionChange: Date?
    let carryover: [PlanItem]
    let urgent: [PlanItem]
    let backlog: [PlanItem]
    let backlogRemainders: [UUID: PlanRemainder]

    init(request: PlanRequest, items: [PlanItem], preferences: PlanPreferences, libraries: [UUID: String],
         catalog: OmniCatalog?, dependencies: [PlanDependency], calendar feed: CalendarBusyFeed.Result,
         now: Date = .now) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard Set(items.lazy.map(\.id)).count == items.count else { throw PlanArchivePolicy.invalidSync }
        let filter = request.filter
        try PlanPolicy.validateDate(filter.focus)
        // The toggle or permission can change while an earlier calendar read is in flight.
        let status: CalendarBusyFeed.Status = request.calendarEnabled ? feed.status : .off
        let visibleFeed = status.showsBusy ? feed : CalendarBusyFeed.Result(status: status)
        let calendar = filter.scope == .week ? WeekConflictSummary.checked(visibleFeed, in: filter.interval) : visibleFeed
        self.calendar = calendar
        let page = try PlanProjection.make(items: items, preferences: preferences, filter: filter, libraries: libraries,
                                           catalog: catalog, projectDisplay: request.projectDisplay,
                                           dependencies: dependencies, busy: calendar.spans, now: now)
        projection = page
        let conflicts = try WeekConflictSummary(request: request, rows: page.rows, items: items, preferences: preferences,
                                                catalog: catalog, dependencies: dependencies, calendar: calendar)
        weekConflicts = conflicts
        // Count independent assignments once, never inherited context or sidebar suggestions.
        if filter.scope == .review {
            unfinishedCount = .zero
            visibleDays = page.days
        } else {
            unfinishedCount = Set(page.rows.lazy.filter(\.isUnfinished).map(\.id)).count
            if let selected = request.activeBreakdown {
                // A summary counts assignments, not inherited OmniFocus context.
                let matching = Set(page.rows.lazy.filter {
                    selected.matches($0, today: request.today, runningIDs: page.runningIDs, conflicts: conflicts)
                }.map(\.id))
                visibleDays = try page.days.map { day in
                    try PlanDay(filtering: day) { matching.contains($0.id) }
                }
            } else {
                visibleDays = request.onlyUnfinished ? try page.days.map { day in
                    try PlanDay(filtering: day) { item in
                        item.isUnfinished && (!filter.hideUnavailable || page.availabilities[item.id]?.isAvailable == true)
                    }
                } : page.days
            }
        }
        let narrowed = request.activeBreakdown != nil || (request.onlyUnfinished && filter.scope != .review)
        visibleRows = narrowed ? PlanDay.uniqueItems(in: visibleDays) : page.rows
        access = GanttMove.Access(catalog: catalog, items: items)
        if request.calendarEnabled && !request.calendarSyncOrigins.isEmpty && filter.scope != .review {
            let useOmni = request.omniEnabled && request.calendarSyncOrigins.contains(.omniFocus)
            calendarEligibility = .init(items: items, catalog: useOmni ? catalog : nil,
                                        settings: preferences.effectiveCapacity)
        } else {
            calendarEligibility = nil
        }
        var layouts = [Date: DayTimelineSnapshot]()
        if request.timeline && (filter.scope == .day || filter.scope == .week) {
            for day in visibleDays {
                try Task.checkCancellation()
                layouts[day.date] = DayTimelineLayout.build(date: day.date, items: day.items,
                    catalog: catalog, timeIndex: page.timeIndex,
                    settings: preferences.effectiveCapacity, busy: calendar.spans)
            }
        }
        timeline = layouts
        try Task.checkCancellation()
        var next = page.nextExecutionChange
        if filter.scope == .week {
            let start = filter.interval.start
            // Keep pins removable after a move in the unrestricted calendar. Once
            // scoped, only reveal assignments authorized by the base projection.
            // The temporary card filters must not change the week's focus.
            let scoped = page.workScope.active || filter.customer != nil || filter.source != nil ||
                !filter.selected.isEmpty || filter.hideUnavailable
            focus = WeekFocusModel.resolved(for: start, preferences: preferences, items: scoped ? page.rows : items)
            let listing = try WeekBacklogModel.listing(in: items, weekStart: start,
                today: request.backlog == .partial ? now : request.today,
                filter: request.backlog, catalog: catalog, preferences: preferences,
                planFilter: filter, timeIndex: page.timeIndex)
            backlog = listing.items
            backlogRemainders = listing.remainders
            if let boundary = listing.nextChange, boundary > now, boundary < (next ?? .distantFuture) {
                next = boundary
            }
        } else {
            focus = []
            backlog = []
            backlogRemainders = [:]
        }
        // Unrestricted pins may follow a task out of this week. Refresh its badge
        // independently without adding it back to this week's counts or reports.
        var activePins = Set<UUID>()
        for pin in focus {
            let state = PlanExecution(pin, at: now, catalog: catalog, settings: preferences.effectiveCapacity)
            if state.status == .doing { activePins.insert(pin.id) }
            if let change = state.nextChange, change > now, change < (next ?? .distantFuture) { next = change }
        }
        focusRunningIDs = activePins
        nextExecutionChange = next
        if filter.scope == .day {
            let day = try DayRoutineModel.morning(in: items, today: filter.focus, catalog: catalog,
                preferences: preferences, filter: filter, timeline: request.timeline)
            carryover = day.carryover
            urgent = request.timeline ? day.suggestions.map(\.item) : []
        } else {
            carryover = []
            urgent = []
        }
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
