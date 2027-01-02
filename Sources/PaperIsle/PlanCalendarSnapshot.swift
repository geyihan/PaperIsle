import Foundation
import IsleCore
import OSLog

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
    var sort: TaskBoardSortPreset = .manual
    var goalTaskIDs: Set<UUID>? = nil

    var activeBreakdown: WeekPlanBreakdown? {
        filter.scope == .week && !onlyUnfinished ? weekBreakdown : nil
    }

    // Only list views host an InlineTaskRow. The weekly backlog has no dated row.
    var supportsInline: Bool { !timeline && filter.scope != .month && filter.scope != .review }
    func requiresDetailedCreation(on date: Date?) -> Bool {
        !supportsInline || (date == nil && filter.scope == .week)
    }
}

struct PlanInlineCreationTransition: Equatable, Sendable {
    static let requiredScope: PlanScope = .week
    static let requiredOrigin: PlanOrigin = .local
    static let weekComponent: Calendar.Component = .weekOfYear

    let fromVersion: UUID
    let toVersion: UUID
    let createdID: UUID
    let weekStart: Date

    static func weekStart(for date: Date, calendar: Calendar = PlanPolicy.calendar) -> Date? {
        guard let interval = calendar.dateInterval(of: weekComponent, for: date),
              interval.duration > 0 else { return nil }
        return interval.start
    }

    static func normalized(_ request: PlanRequest, version: UUID, weekStart: Date) -> PlanRequest {
        var filter = request.filter
        filter.focus = weekStart
        return PlanRequest(
            version: version,
            restricted: request.restricted,
            filter: filter,
            omniEnabled: request.omniEnabled,
            projectDisplay: request.projectDisplay,
            calendarEnabled: request.calendarEnabled,
            calendarRevision: request.calendarRevision,
            zone: request.zone,
            today: request.today,
            timeline: request.timeline,
            backlog: request.backlog,
            onlyUnfinished: request.onlyUnfinished,
            calendarSyncOrigins: request.calendarSyncOrigins,
            weekBreakdown: request.weekBreakdown,
            sort: request.sort,
            goalTaskIDs: request.goalTaskIDs
        )
    }

    static func compatibleRequests(_ from: PlanRequest, _ to: PlanRequest, weekStart: Date? = nil,
                                   calendar: Calendar = PlanPolicy.calendar) -> Bool {
        guard from.version != to.version,
              from.filter.scope == requiredScope, to.filter.scope == requiredScope,
              !from.timeline, !to.timeline,
              !from.restricted, !to.restricted,
              from.filter.customer == nil, to.filter.customer == nil,
              let fromWeek = Self.weekStart(for: from.filter.focus, calendar: calendar),
              let toWeek = Self.weekStart(for: to.filter.focus, calendar: calendar),
              fromWeek == toWeek
        else { return false }
        if let weekStart, fromWeek != weekStart { return false }
        return normalized(from, version: from.version, weekStart: fromWeek) ==
            normalized(to, version: from.version, weekStart: toWeek)
    }

    static func make(from rendered: PlanRequest, to request: PlanRequest, createdID: UUID?,
                     savedID: UUID, origin: PlanOrigin, planned: Date?,
                     calendar: Calendar = PlanPolicy.calendar) -> Self? {
        guard origin == requiredOrigin,
              createdID == savedID,
              let planned,
              let renderedWeek = Self.weekStart(for: rendered.filter.focus, calendar: calendar),
              let plannedWeek = Self.weekStart(for: planned, calendar: calendar),
              plannedWeek == renderedWeek,
              compatibleRequests(rendered, request, weekStart: renderedWeek, calendar: calendar)
        else { return nil }
        return Self(fromVersion: rendered.version, toVersion: request.version,
                    createdID: savedID, weekStart: renderedWeek)
    }

    func allows(from rendered: PlanRequest?, to request: PlanRequest, createdID: UUID?,
                calendar: Calendar = PlanPolicy.calendar) -> Bool {
        guard let rendered,
              createdID == self.createdID,
              rendered.version == fromVersion,
              request.version == toVersion
        else { return false }
        return Self.compatibleRequests(rendered, request, weekStart: weekStart, calendar: calendar)
    }

    static func highlightTimerID(createdID: UUID?, transition: Self?) -> UUID? {
        guard let createdID, transition?.createdID != createdID else { return nil }
        return createdID
    }
}

/// Constructed once per request, on the same background worker as the validated projection.
/// No global cache: a new generation, scope, calendar revision or time zone invalidates the entire page.
struct PlanCalendarSnapshot: Sendable {
    let projection: PlanProjection
    let capacityNeedsReview: Bool
    let visibleDays: [PlanDay]
    let visibleRows: [PlanItem]
    let hierarchy: PlannerListHierarchy
    let weekDetailHierarchy: PlannerListHierarchy
    let backlogHierarchy: PlannerListHierarchy
    private let navigationRows: [PlanItem]

    func keyboardRows(timelineIDs: Set<UUID>) -> [PlanItem] {
        timeline.isEmpty ? navigationRows : navigationRows.filter { timelineIDs.contains($0.id) }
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
         now: Date = .now, derivedSnapshot: PlanDerivedSnapshot? = nil) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard Set(items.lazy.map(\.id)).count == items.count else { throw PlanArchivePolicy.invalidSync }
        let filter = request.filter
        try PlanPolicy.validateDate(filter.focus)
        let derived = try derivedSnapshot ?? PlanDerivedSnapshot(
            items: items, catalog: catalog, preferences: preferences,
            dependencies: dependencies, now: now, generation: request.version
        )
        try derived.requireCompatible(with: request.version)
        // The toggle or permission can change while an earlier calendar read is in flight.
        let status: CalendarBusyFeed.Status = request.calendarEnabled ? feed.status : .off
        let visibleFeed = status.showsBusy ? feed : CalendarBusyFeed.Result(status: status)
        let calendar = filter.scope == .week ? WeekConflictSummary.checked(visibleFeed, in: filter.interval) : visibleFeed
        self.calendar = calendar
        let page = try PlanProjection.make(items: items, preferences: preferences, filter: filter, libraries: libraries,
                                           catalog: catalog, projectDisplay: request.projectDisplay,
                                           dependencies: dependencies, busy: calendar.spans, now: now,
                                           derivedSnapshot: derived)
        projection = page
        capacityNeedsReview = PlannerVisibleCapacity.needsReview(page.rows, in: filter.interval)
        let conflicts = try WeekConflictSummary(request: request, rows: page.rows, items: items, preferences: preferences,
                                                catalog: catalog, dependencies: dependencies, calendar: calendar)
        weekConflicts = conflicts
        // Count independent assignments once, never inherited context or sidebar suggestions.
        let filteredDays: [PlanDay]
        if filter.scope == .review {
            unfinishedCount = .zero
            filteredDays = page.days
        } else {
            unfinishedCount = Set(page.rows.lazy.filter(\.isUnfinished).map(\.id)).count
            if let selected = request.activeBreakdown {
                // A summary counts assignments, not inherited OmniFocus context.
                let matching = Set(page.rows.lazy.filter {
                    selected.matches($0, today: request.today, runningIDs: page.runningIDs, conflicts: conflicts)
                }.map(\.id))
                filteredDays = try page.days.map { day in
                    try PlanDay(filtering: day) { matching.contains($0.id) }
                }
            } else {
                filteredDays = request.onlyUnfinished ? try page.days.map { day in
                    try PlanDay(filtering: day) { item in
                        item.isUnfinished && (!filter.hideUnavailable || page.availabilities[item.id]?.isAvailable == true)
                    }
                } : page.days
            }
        }
        // The list order never drives timeline geometry, reports, or the
        // original assignment order used for calendar operations.
        let goalIDs = filter.scope == .review ? nil : request.goalTaskIDs
        let scopedDays: [PlanDay]
        if let goalIDs {
            scopedDays = try filteredDays.map { day in
                try PlanDay(filtering: day) { goalIDs.contains($0.id) }
            }
        } else {
            scopedDays = filteredDays
        }
        let sorting = request.supportsInline && request.sort != .manual
        visibleDays = sorting ? try scopedDays.map {
            try PlanDay(sorting: $0, by: request.sort, projection: page,
                        catalog: request.omniEnabled ? catalog : nil)
        } : scopedDays
        let narrowed = goalIDs != nil || request.activeBreakdown != nil || (request.onlyUnfinished && filter.scope != .review)
        visibleRows = narrowed || sorting ? PlanDay.uniqueItems(in: visibleDays) : page.rows
        if sorting {
            let count = visibleRows.count
            PlanArchivePolicy.log.debug("Calendar list sorted, rule=\(request.sort.rawValue, privacy: .public), rows=\(count, privacy: .public)")
        }
        // Keep parent labels inside the same source, work, customer and grouping
        // boundaries. A temporary calendar filter must not change the backlog.
        let base = filter.scope == .month ? PlannerListHierarchy.empty :
            try PlannerListHierarchy.scoped(items: items, catalog: request.omniEnabled ? catalog : nil,
                                            preferences: preferences, filter: filter)
        // The summary covers every independent assignment in the selected
        // week even while the calendar is displaying a different breakdown.
        weekDetailHierarchy = filter.scope == .week && !base.isEmpty
            ? base.restricting(to: Set(page.rows.map(\.id))) : .empty
        if !base.isEmpty && request.activeBreakdown != nil {
            hierarchy = base.restricting(to: Set(visibleRows.map(\.id)))
        } else if !base.isEmpty && filter.scope != .review && (goalIDs != nil || request.onlyUnfinished || filter.hideUnavailable) {
            let reference = filter.scope == .unscheduled ? request.today : filter.focus
            let allowed = items.lazy.filter { item in
                if let goalIDs, !goalIDs.contains(item.id) { return false }
                if request.onlyUnfinished && !item.isUnfinished { return false }
                guard filter.hideUnavailable && item.isUnfinished else { return true }
                if let availability = page.availabilities[item.id] { return availability.isAvailable }
                // Earlier carryover and urgent items can be outside this day's assignments.
                return DayRoutineModel.visibleForReport(item, referenceDay: reference, time: page.timeIndex, catalog: catalog)
            }
            hierarchy = base.restricting(to: Set(allowed.map(\.id)))
        } else {
            hierarchy = base
        }
        access = GanttMove.Access(catalog: catalog, items: items)
        if request.calendarEnabled && !request.calendarSyncOrigins.isEmpty && filter.scope != .review {
            let useOmni = request.omniEnabled && request.calendarSyncOrigins.contains(.omniFocus)
            calendarEligibility = .init(items: items, catalog: useOmni ? catalog : nil,
                                        settings: preferences.effectiveCapacity)
        } else {
            calendarEligibility = nil
        }
        var layouts = [Date: DayTimelineSnapshot]()
        var ordered = [PlanItem](), visited = Set<UUID>()
        let grid = request.timeline && (filter.scope == .day || filter.scope == .week)
        for day in visibleDays where grid || !base.isEmpty {
            try Task.checkCancellation()
            // A follower supplies context only. The keyboard and compact band
            // must agree on actual assignments before applying preview limits.
            let assignments = base.isEmpty ? day.items : day.outline.rows.compactMap { $0.isContext ? nil : $0.item }
            if !base.isEmpty { ordered.append(contentsOf: assignments.filter { visited.insert($0.id).inserted }) }
            if grid {
                let data = DayTimelineLayout.build(date: day.date, items: day.items,
                    catalog: catalog, timeIndex: page.timeIndex,
                    settings: preferences.effectiveCapacity, busy: calendar.spans,
                    effectiveDues: page.effectiveDues, derivedSnapshot: page.derived)
                layouts[day.date] = base.isEmpty ? data : data.orderingUntimed(by: assignments)
            }
        }
        navigationRows = base.isEmpty ? visibleRows : ordered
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
            let resolvedFocus = WeekFocusModel.resolved(for: start, preferences: preferences, items: scoped ? page.rows : items)
            focus = goalIDs.map { ids in resolvedFocus.filter { ids.contains($0.id) } } ?? resolvedFocus
            let listing = try WeekBacklogModel.listing(in: items, weekStart: start,
                today: request.backlog == .partial ? now : request.today,
                filter: request.backlog, catalog: catalog, preferences: preferences,
                planFilter: filter, timeIndex: page.timeIndex)
            if !base.isEmpty && (goalIDs != nil || filter.hideUnavailable) {
                let today = PlanPolicy.calendar.startOfDay(for: request.today)
                backlogHierarchy = base.restricting(to: Set(items.lazy.filter {
                    (goalIDs?.contains($0.id) ?? true) && (!filter.hideUnavailable ||
                        DayRoutineModel.visibleForReport($0, referenceDay: today, time: page.timeIndex, catalog: catalog))
                }.map(\.id)))
            } else {
                backlogHierarchy = base
            }
            // "First N" in the batch picker follows the visible task order.
            // Context headings must never enter selection or drop validation.
            let backlogItems = goalIDs.map { ids in listing.items.filter { ids.contains($0.id) } } ?? listing.items
            backlog = try backlogHierarchy.orderedAssignments(backlogItems)
            backlogRemainders = goalIDs.map { ids in listing.remainders.filter { ids.contains($0.key) } } ?? listing.remainders
            if let boundary = listing.nextChange, boundary > now, boundary < (next ?? .distantFuture) {
                next = boundary
            }
        } else {
            focus = []
            backlog = []
            backlogHierarchy = .empty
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
                preferences: preferences, filter: filter, timeline: request.timeline, dependencies: dependencies)
            carryover = goalIDs.map { ids in day.carryover.filter { ids.contains($0.id) } } ?? day.carryover
            let suggestions = request.timeline ? day.suggestions.map(\.item) : []
            urgent = goalIDs.map { ids in suggestions.filter { ids.contains($0.id) } } ?? suggestions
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

private extension DayTimelineSnapshot {
    /// Preserve overlap columns even when a parent and child have identical
    /// titles, start times and durations. Only the untimed strip changes order.
    func orderingUntimed(by assignments: [PlanItem]) -> Self {
        guard !untimedItems.isEmpty else { return self }
        let untimedIDs = Set(untimedItems.map(\.id))
        return Self(date: date, timedBlocks: timedBlocks,
                    untimedItems: assignments.filter { untimedIDs.contains($0.id) },
                    allDayMeetings: allDayMeetings, meetingBlocks: meetingBlocks)
    }
}

private extension PlannerListHierarchy {
    func orderedAssignments(_ items: [PlanItem]) throws -> [PlanItem] {
        guard !isEmpty, !items.isEmpty else { return items }
        let rows = try outline(for: items).rows
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = rows.compactMap { $0.title == nil ? byID[$0.id] : nil }
        guard ordered.count == items.count else { throw PlanArchivePolicy.invalidSync }
        return ordered
    }
}
