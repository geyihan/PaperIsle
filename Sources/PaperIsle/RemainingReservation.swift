import Foundation
import IsleCore

/// A continuation is an append-only change to one execution. The original
/// reservations stay occupied, including the first one mirrored to Calendar.
struct RemainingReservation {
    private enum Rule {
        static let unavailable = Problem("仅可为当前范围内未完成的纸屿或 Markdown 末级分段任务补排。")
        static let covered = Problem("未来时段已覆盖确认的剩余时长，无需重复安排。")
        static let active = Problem("当前分段尚未结束，请结束后核对剩余时长再补排。")
        static let exhausted = Problem("已达到分段数量上限，请先调整原有时段。")
        static let beforeFirst = Problem("补排不能早于首段结束时间，请保留首段并另选空档。")
        static let weekend = Problem("目标落在周末，请先勾选「包含周末」。")
        static func overEstimate(_ minutes: Int) -> Problem {
            Problem("保留原有时段后，补排将超出总估时 \(PlanTimeModel.formatMinutes(minutes))。请单独改期未执行的时段，或先核对总估时。")
        }
    }

    private let item: PlanItem
    private let active: Bool
    let minutes: Int

    /// Rank a batch by the size of the actual gap, not by the work already
    /// booked. The full request is rebuilt from the fresh clock on approval.
    init(item: PlanItem, remaining: Int, now: Date) throws {
        guard item.scheduleParts != nil, item.origin != .omniFocus,
              PlanCapacitySettings.estimatedRange.contains(remaining),
              remaining <= (item.estimatedMinutes ?? PlanCapacitySettings.estimatedRange.upperBound)
        else { throw Rule.unavailable }
        let effort = try PlanRemainder(item: item, now: now)
        self.item = item
        self.active = effort.active
        self.minutes = max(.zero, remaining - effort.futureMinutes)
    }

    func propose(range: DateInterval, now: Date, feed: CalendarBusyFeed.Result, enabled: Bool, readable: Bool,
                 items: [PlanItem], catalog: OmniCatalog?, preferences: PlanPreferences,
                 dependencies: [PlanDependency], includeWeekends: Bool, options: SmartSlotOptions,
                 checkedLags: GanttLagArchive.Snapshot, placement: Date?, excludingStored: Set<UUID> = []) throws
        -> (slots: [DateInterval], updated: PlanItem) {
        try Task.checkCancellation()
        let calendar = PlanPolicy.calendar
        let settings = preferences.effectiveCapacity
        guard item.schedulePinned != true, PlanPartsEditorDraft.allows(item, settings: settings),
              let parts = item.scheduleParts, let first = parts.first else { throw Rule.unavailable }
        try PlanPartsEditorDraft.verifyZone(item)
        guard !active else { throw Rule.active }
        guard minutes > .zero else { throw Rule.covered }
        guard parts.count < PlanSchedulePart.maximumCount else { throw Rule.exhausted }
        if let estimate = item.estimatedMinutes {
            let overflow = item.scheduledPartMinutes + minutes - estimate
            guard overflow <= .zero else { throw Rule.overEstimate(overflow) }
        }

        let index = try GanttDateBounds.Index(timeBlocks: items, catalog: catalog)
        guard index.items[item.id] == item else { throw PlanArchivePolicy.stale }
        let bounds = try index.resolve(item)
        let request = SmartSlotRequest(item: item, day: range.start, version: checkedLags.version)
        var limits = try SmartSlotPlan.limits(request, range: range, bounds: bounds, now: now)
        let firstEnd = try first.interval().end
        if let placement {
            guard placement >= firstEnd else { throw Rule.beforeFirst }
            guard includeWeekends || !calendar.isDateInWeekend(placement) else { throw Rule.weekend }
        }
        // The first reservation cannot change identity. Later ones may bound
        // a usable gap in the middle, without unlocking or moving a single pin.
        limits.start = max(limits.start, firstEnd)
        guard limits.start < limits.end else { throw Rule.beforeFirst }
        let board = try TaskBoardScope(items: items, catalog: catalog, version: checkedLags.version,
            enabled: catalog != nil, preferences: preferences, dependencies: dependencies, now: limits.start)
        guard let card = board.cards[item.reviewIdentity], card.item == item,
              GanttMove.Access(catalog: catalog, items: items).canSchedule(item) else { throw Rule.unavailable }
        guard card.action == .ready else { throw SmartSlotPlan.Rule.dependency }
        let window = try SmartSlotPlan.constrained(limits, item: item, records: index.items, catalog: catalog,
            dependencies: dependencies, lags: checkedLags, preferences: preferences)
        let occupied = try board.occupiedTasks(excluding: nil, items: items, catalog: catalog, preferences: preferences,
                                                excludingStored: excludingStored)
        let plan = try GanttSlotPlan(range: range, now: now, settings: settings, feed: feed, enabled: enabled,
            readable: readable, scheduled: occupied, catalog: catalog, includeWeekends: includeWeekends,
            meetingBudget: .civilDay, extendingTaskID: item.id)
        let slots = try RemainingSlotSelection.slots(days: plan.days, minutes: minutes, window: window,
            now: now, options: options, availableParts: PlanSchedulePart.maximumCount - parts.count, placement: placement)
        let additions = try slots.map { slot -> PlanSchedulePart in
            guard let clock = PlanClock(date: slot.start, in: calendar.timeZone),
                  let length = Int(exactly: slot.duration / GanttSlotPlan.secondsPerMinute)
            else { throw PlanPolicy.invalid }
            let part = PlanSchedulePart(day: calendar.startOfDay(for: slot.start), clock: clock, minutes: length)
            guard try part.interval() == slot else { throw PlanPolicy.invalid }
            return part
        }
        var updated = item
        try updated.setScheduleParts(parts + additions)
        guard updated.scheduleParts?.first == first, updated.scheduledPartMinutes == item.scheduledPartMinutes + minutes
        else { throw PlanArchivePolicy.stale }
        try bounds.validateParts(for: updated)
        try updated.validate()
        return (slots, updated)
    }
}
