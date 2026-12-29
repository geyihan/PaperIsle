import Foundation

/// Use the already scoped rows for names, drag sources and navigation. Free time
/// is computed separately from the complete archive, including hidden reservations.
struct TodayAgendaProjection: Sendable {
    let session = UUID()
    let version: UUID
    let pending: [TodayAgenda.Block]
    let completed: [TodayAgenda.Block]
    let destinations: [UUID: TodayAgenda.Block]
    var timed: Set<UUID> { Set(destinations.keys) }
    let draggable: Set<UUID>

    init(page: OmniTodayIndex.Page, now: Date, version: UUID, catalog: OmniCatalog?,
         settings: PlanCapacitySettings) throws {
        try PlanPolicy.validateDate(now)
        let calendar = PlanPolicy.calendar
        guard let today = calendar.dateInterval(of: .day, for: now) else { throw PlanPolicy.invalid }
        var pending = [TodayAgenda.Block](), completed = [TodayAgenda.Block]()
        var draggable = Set<UUID>()
        for group in OmniTodayIndex.Group.allCases {
            for row in page.rows(in: group) {
                try Task.checkCancellation()
                let item = row.item
                if row.canInspect, !row.hasChildren, item.isUnfinished, row.schedule?.inherited != true,
                   item.schedulePinned != true, !GanttScheduleSpan.isMilestone(item, settings: settings) {
                    draggable.insert(item.id)
                }
                let project = row.project?.fullName ?? item.project?.fullName
                let parent = page.hierarchy.parentTitle(of: row.id).map { PlanOutlineUI.parent + " " + $0 }
                func add(_ interval: DateInterval, part: UUID? = nil, marker: String? = nil) {
                    guard interval.start < today.end,
                          marker == nil ? interval.end > today.start : interval.start >= today.start else { return }
                    let visible = DateInterval(start: max(today.start, interval.start), end: min(today.end, interval.end))
                    let phase = part == nil ? row.phase : row.phase?.inReservation(interval, now: now)
                    let detail = [marker, parent, project, phase?.label].compactMap { $0 }.joined(separator: OmniTodayUI.separator)
                    let block = TodayAgenda.Block(taskID: row.id, partID: part, title: item.title,
                                                  detail: detail, interval: visible)
                    if group == .completed { completed.append(block) } else { pending.append(block) }
                }
                if let parts = item.scheduleParts {
                    for part in parts where part.displayDay(in: calendar) == today.start && part.uses(calendar.timeZone) {
                        if let interval = try? part.interval(calendar: calendar) { add(interval, part: part.id) }
                    }
                } else if row.schedule?.inherited == true || GanttScheduleSpan.isMilestone(item, settings: settings) {
                    if let start = row.plannedTime {
                        let label = row.schedule?.inherited == true ? OmniTodayUI.following : OmniTodayUI.milestone
                        add(.init(start: start, duration: .zero), marker: label)
                    }
                } else if let interval = try? PlannerTimeConflicts.fixedBlock(for: item, catalog: catalog, settings: settings) {
                    add(interval)
                }
            }
        }
        self.version = version
        self.pending = pending
        self.completed = completed
        // Parts in a validated task are chronological. Resolve the displayed
        // time and navigation anchor together, once per visible task.
        self.destinations = try Dictionary(grouping: pending + completed, by: \.taskID).compactMapValues { blocks in
            try Task.checkCancellation()
            guard let first = blocks.first else { return nil }
            return TodayAgenda.Line.destination(in: blocks.map(TodayAgenda.Line.task), taskID: first.taskID, at: now)
        }
        self.draggable = draggable
    }

    func blocks(in scope: OmniTodayScope) -> [TodayAgenda.Block] {
        switch scope {
        case .all: pending + completed
        case .pending: pending
        case .completed: completed
        }
    }
}
