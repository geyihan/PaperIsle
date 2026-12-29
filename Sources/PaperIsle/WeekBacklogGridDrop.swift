import Foundation
import CoreGraphics
import IsleCore

/// One civil-time slot. The preview and the final proposal use the same snap,
/// duration, time zone and deadline rules. A default reservation is never an estimate edit.
struct WeekGridDrop {
    enum Warning: String {
        case deadline = "结束超期"
        case busy = "日历忙碌"
        case task = "任务重叠"
        case overnight = "跨天"
    }

    struct Receipt: Equatable, Sendable {
        let gridSession: UUID
        let payload: PlanDragPayload?
        let day: Date
        let minute: Int
        let zone: TimeZone
    }

    /// Providers can finish out of order. A released pointer and a decoded
    /// payload are one transaction across all seven day columns.
    enum Delivery: Equatable, Sendable {
        case idle
        case waiting(UUID)
        case received(Receipt)

        mutating func begin() -> UUID {
            let token = UUID()
            self = .waiting(token)
            return token
        }

        mutating func finish(_ receipt: Receipt, token: UUID) {
            guard self == .waiting(token) else { return }
            self = .received(receipt)
        }
    }

    static let stale = Problem("拖动来源或当前视图已变化，未修改排期。")
    static let ineligible = Problem("此任务不支持拖动排期。")
    static let splitTask = Problem("请在任务详情中调整分段排期。")
    static let futureOnly = Problem("请把待补时长拖到尚未开始的空档。")

    let clock: PlanClock
    let minutes: Int
    let interval: DateInterval
    let exceedsDue: Bool
    private let appending: Bool

    static func minute(y: CGFloat, hourHeight: CGFloat) -> Int? {
        let height = DayTimelineLayout.y(forMinute: PlanClock.minutesPerDay, hourHeight: hourHeight)
        guard height.isFinite, height > .zero, y.isFinite, y >= .zero, y < height else { return nil }
        return DayTimelineLayout.snappedMinute(forY: y, hourHeight: hourHeight)
    }

    init(item: PlanItem, day: Date, minute: Int, catalog: OmniCatalog?, settings: PlanCapacitySettings,
         bounds: GanttDateBounds = .init(), calendar: Calendar = PlanPolicy.calendar, partID: UUID? = nil,
         remainder: PlanRemainder? = nil, now: Date = .now) throws {
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(item.due)
        guard day == calendar.startOfDay(for: day), (.zero..<PlanClock.minutesPerDay).contains(minute),
              minute.isMultiple(of: DayTimelineLayout.snapMinutes) else { throw PlanPolicy.invalid }
        clock = PlanClock(hour: minute / PlanClock.minutesPerHour, minute: minute % PlanClock.minutesPerHour)
        appending = remainder != nil
        if let partID {
            // PlanPolicy uses an autoupdating zone, which is not equal to the
            // fixed TimeZone.current even when both identify the same region.
            guard !appending, calendar.timeZone.identifier == TimeZone.current.identifier else { throw Self.stale }
            let edit = try GridPartEdit(original: item, id: partID, day: day, clock: clock, bounds: bounds)
            minutes = edit.moved.minutes
            interval = try edit.moved.interval()
            // The segment model rejects deadline overruns, including ancestor limits.
            exceedsDue = false
            return
        }
        guard appending == (item.scheduleParts != nil) else { throw Self.splitTask }
        try bounds.validateTimeBlock(for: item, day: day, clock: clock, zone: calendar.timeZone)
        if let remainder {
            // Preview only the unreserved work. The batch engine checks the selected
            // duration, all calendar occupancy and the existing parts again.
            try PlanPolicy.validateDate(now)
            guard WeekBacklogModel.canAppend(item, remainder: remainder),
                  let gap = remainder.gapMinutes, PlanCapacitySettings.estimatedRange.contains(gap),
                  let start = clock.exactDate(on: day, in: calendar.timeZone) else { throw Self.ineligible }
            guard start >= now else { throw Self.futureOnly }
            minutes = gap
            interval = DateInterval(start: start, duration: TimeInterval(gap) * GanttSlotPlan.secondsPerMinute)
            try PlanPolicy.validateDate(interval.end)
        } else {
            let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
            guard estimate != nil || PlanCapacitySettings.blockChoices.contains(settings.defaultBlockMinutes)
            else { throw PlanCapacitySettings.invalid }
            let duration = estimate ?? settings.defaultBlockMinutes
            interval = try MeetingSchedule.interval(day: day, clock: clock, minutes: duration, calendar: calendar)
            minutes = max(DayTimelineLayout.minBlockMinutes, duration)
        }
        if let due = bounds.deadline(item.due) {
            let dateOnly = item.origin != .omniFocus && due == calendar.startOfDay(for: due)
            let limit = dateOnly ? calendar.dateInterval(of: .day, for: due)?.end : due
            exceedsDue = interval.end > (limit ?? due)
        } else {
            exceedsDue = false
        }
    }

    /// Only the current column is shown here. The full calendar check still runs at commit.
    func warning(for item: PlanItem, snapshot: DayTimelineSnapshot?, calendarVisible: Bool,
                 settings: PlanCapacitySettings = .init()) -> Warning? {
        if exceedsDue { return .deadline }
        let start = clock.totalMinutes, end = start + minutes
        if calendarVisible, snapshot?.meetingBlocks.contains(where: {
            !$0.displayOnly && $0.startMinute < end && start < $0.endMinute
        }) == true { return .busy }
        if snapshot?.timedBlocks.contains(where: {
            (appending || $0.item.id != item.id) && $0.startMinute < end && start < $0.endMinute &&
                $0.item.isUnfinished && !GanttScheduleSpan.isMilestone($0.item, settings: settings)
        }) == true { return .task }
        return end > PlanClock.minutesPerDay ? .overnight : nil
    }

    private static func source(_ receipt: Receipt, gridSession: UUID, visibleDates: [Date],
                               items: [PlanItem], version: UUID) throws -> (PlanDragPayload, PlanItem) {
        guard receipt.gridSession == gridSession, receipt.zone == .current,
              visibleDates.count <= PlanPolicy.weekDays, Set(visibleDates).count == visibleDates.count,
              visibleDates.contains(receipt.day),
              let payload = receipt.payload, payload.storeGeneration == version,
              items.count <= PlanPolicy.maxItems,
              let item = items.first(where: { $0.id == payload.taskID }) else { throw stale }
        return (payload, item)
    }

    /// An append never leaves this route as a whole-task move. A filtered rail
    /// can change while AppKit is decoding the provider, even within one revision.
    static func resolveRemainder(_ receipt: Receipt, gridSession: UUID, backlogSession: UUID?,
                                 backlogItems: [PlanItem], visibleDates: [Date], items: [PlanItem],
                                 version: UUID, access: GanttMove.Access, settings: PlanCapacitySettings,
                                 displayed: PlanRemainder, now: Date) throws -> (item: PlanItem, start: Date) {
        let (payload, item) = try source(receipt, gridSession: gridSession, visibleDates: visibleDates,
                                         items: items, version: version)
        guard payload.sessionID != gridSession, payload.sessionID == backlogSession,
              payload.fromBacklog, payload.partID == nil, backlogItems.count <= PlanPolicy.maxItems,
              backlogItems.contains(item), access.canSchedule(item) else { throw stale }
        let current = try PlanRemainder(item: item, now: now)
        guard current == displayed else { throw stale }
        let bounds = try GanttDateBounds.timeBlock(for: item, items: items, catalog: nil)
        let slot = try Self(item: item, day: receipt.day, minute: receipt.minute, catalog: nil,
                            settings: settings, bounds: bounds, remainder: current, now: now)
        return (item, slot.interval.start)
    }

    /// Decode asynchronously, then validate against the *current* projection. A rail
    /// payload is scoped to its filtered rows, an in-grid payload to its visible blocks.
    static func resolve(_ receipt: Receipt, gridSession: UUID, backlogSession: UUID?,
                        backlogItems: [PlanItem], visibleTasks: Set<UUID>, visibleDates: [Date],
                        items: [PlanItem], version: UUID, access: GanttMove.Access,
                        catalog: OmniCatalog?, settings: PlanCapacitySettings,
                        visibleBlocks: Set<DayTimelineBlock.GridID> = []) throws -> DayTimelineTimeProposal? {
        guard backlogItems.count <= PlanPolicy.maxItems else { throw stale }
        let (payload, item) = try source(receipt, gridSession: gridSession, visibleDates: visibleDates,
                                         items: items, version: version)
        if let id = payload.partID {
            guard payload.sessionID == gridSession, !payload.fromBacklog,
                  visibleTasks.contains(item.id), visibleBlocks.contains(.init(taskID: item.id, partID: id)),
                  let parts = item.scheduleParts, parts.count <= PlanSchedulePart.maximumCount,
                  let source = parts.first(where: { $0.id == id }) else { throw stale }
            try PlanPolicy.validateDate(source.day)
            guard visibleDates.contains(PlanPolicy.calendar.startOfDay(for: source.day)) else { throw stale }
            guard access.canSchedule(item) else { throw ineligible }
            let bounds = try GanttDateBounds.timeBlock(for: item, items: items, catalog: catalog)
            let slot = try Self(item: item, day: receipt.day, minute: receipt.minute, catalog: catalog,
                                settings: settings, bounds: bounds, partID: id)
            if source.day == receipt.day && source.clock == slot.clock { return nil }
            return DayTimelineTimeProposal(item: item, targetDay: receipt.day, targetClock: slot.clock,
                                           targetEstimatedMinutes: nil, version: version, partID: id)
        }
        guard item.scheduleParts == nil else { throw splitTask }
        try PlanPolicy.validateDate(item.planned)
        let currentClock = item.planned.flatMap { DayTimelineLayout.resolvedClock(for: item, on: $0, catalog: catalog) }
        if payload.sessionID == gridSession {
            guard visibleTasks.contains(item.id), let planned = item.planned,
                  visibleDates.contains(PlanPolicy.calendar.startOfDay(for: planned)),
                  payload.fromBacklog == (currentClock == nil) else { throw stale }
        } else {
            guard payload.sessionID == backlogSession, payload.fromBacklog, backlogItems.contains(item)
            else { throw stale }
        }
        guard access.canSchedule(item) else { throw ineligible }
        let bounds = try GanttDateBounds.timeBlock(for: item, items: items, catalog: catalog)
        let slot = try Self(item: item, day: receipt.day, minute: receipt.minute,
                            catalog: catalog, settings: settings, bounds: bounds)
        if let planned = item.planned, PlanPolicy.calendar.isDate(planned, inSameDayAs: receipt.day),
           currentClock == slot.clock { return nil }
        return DayTimelineTimeProposal(item: item, targetDay: receipt.day, targetClock: slot.clock,
                                       targetEstimatedMinutes: nil, version: version)
    }
}
