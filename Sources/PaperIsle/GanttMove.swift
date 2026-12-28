import Foundation
import IsleCore
import OSLog

/// A drag proposes a single change to a task's own plan. The displayed bar
/// may include a borrowed day or a clipped deadline, neither of which is input.
struct GanttMove: Identifiable {
    private enum Rule {
        static let unavailable = Problem("只能拖动有独立计划日、未完成且不重复的末级任务。")
        static let unchanged = Problem("计划日没有变化。")
        static let lateTime = Problem("原计划时刻晚于当天的截止时间，无法写回 OmniFocus。")
        static let zoneChanged = Problem("系统时区已改变，请重新打开改期预览。")
        static let clock = Problem("无法在新日期唯一确定原计划时刻，请在任务详情中核对。")
        static let remoteUnchanged = Problem("OmniFocus 已安排在这一天。仅需修改本机计划。")
    }

    /// Build once from the complete, validated snapshot. Visible child rows
    /// alone cannot identify a hidden group, historical copy or recurring parent.
    struct Access: Sendable {
        private let external: OmniCompletionAccess
        private let localParents: Set<UUID>

        init(catalog: OmniCatalog?, items: [PlanItem]) {
            localParents = Set(items.compactMap(\.localParentID))
            if let catalog, catalog.completionStates != nil {
                external = OmniCompletionAccess(enabled: true, catalog: catalog, items: items)
            } else {
                external = .disabled
            }
        }

        func canSchedule(_ item: PlanItem) -> Bool {
            guard item.status == .todo || item.status == .doing, !item.missing,
                  item.moves.count < PlanPolicy.maxMoves else { return false }
            guard item.origin == .omniFocus else { return !localParents.contains(item.id) }
            guard let id = item.remoteID else { return false }
            return external.allows(item) && external.marker(item) == nil && !external.belongsToSeries(id)
        }

        func canMove(_ item: PlanItem) -> Bool {
            item.scheduleParts == nil && item.planned != nil && canSchedule(item)
        }
    }

    let id = UUID()
    let item: PlanItem
    let target: Date
    let kind: GanttDragKind
    let targetDurationDays: Int?
    let version: UUID
    let zone: TimeZone
    let remoteTime: Date?
    let bounds: GanttDateBounds

    @MainActor
    init(item: PlanItem, target: Date, version: UUID, store: PlanStore,
         kind: GanttDragKind = .shiftBody, targetDurationDays: Int? = nil) throws {
        try PlanPolicy.validateDate(target)
        try item.validate()
        guard store.issue == nil else { throw PlanArchivePolicy.unavailable }
        guard store.generation == version, store.items.contains(item) else { throw PlanArchivePolicy.stale }
        if kind != .resizeRight && kind != .moveDue {
            guard item.moves.count < PlanPolicy.maxMoves else { throw PlanArchivePolicy.historyFull }
        }
        let access = Access(catalog: store.catalog, items: store.items)
        if kind == .moveDue {
            guard item.due != nil && access.canSchedule(item) else { throw Rule.unavailable }
        } else {
            guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
            guard access.canMove(item) else { throw Rule.unavailable }
        }
        var byID = [UUID:PlanItem]()
        for record in store.items {
            guard byID.updateValue(record, forKey: record.id) == nil else { throw PlanPolicy.invalid }
        }
        bounds = try GanttDateBounds.Index(items: byID, catalog: item.origin == .omniFocus ? store.catalog : nil)
            .resolve(item)
        self.item = item
        self.kind = kind
        self.targetDurationDays = targetDurationDays
        self.version = version
        zone = .current
        remoteTime = item.remoteID.flatMap { store.catalog?.plannedDates?[$0] }
        // Keep an out-of-deadline proposal editable. Only a validated date
        // can reach either save path, even if the picker changes after a drag.
        self.target = PlanPolicy.calendar.startOfDay(for: target)
        try PlanPolicy.validateDate(self.target)
        let trace = id.uuidString
        PlanArchivePolicy.log.debug("Gantt move preview \(trace, privacy: .public)")
    }

    private func checkedDay(_ date: Date) throws -> Date {
        try PlanPolicy.validateDate(date)
        guard zone == .current else { throw Rule.zoneChanged }
        let calendar = PlanPolicy.calendar
        let day = calendar.startOfDay(for: date)
        try PlanPolicy.validateDate(day)
        guard let before = item.planned, !calendar.isDate(before, inSameDayAs: day) else { throw Rule.unchanged }
        if PlanDeadline.conflicts(day: day, due: item.due) { throw PlanDeadline.exceeded }
        return day
    }

    private func checkedLocalDay(_ date: Date) throws -> Date {
        guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
        let target = try checkedDay(date)
        try bounds.validateTimeBlock(for: item, day: target, clock: item.plannedClock, zone: zone)
        return target
    }

    func validate(day: Date, remote: Bool) throws {
        if remote { _ = try remoteDate(day: day) }
        else { _ = try checkedLocalDay(day) }
    }

    /// Retain the original local clock, including fractions of a second.
    /// A DST gap or fold has no unique instant and needs an explicit edit.
    static func preservingTime(_ original: Date, on day: Date, in zone: TimeZone) throws -> Date {
        try PlanPolicy.validateDate(original)
        try PlanPolicy.validateDate(day)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let clock = calendar.dateComponents([.hour, .minute, .second], from: original)
        guard let hour = clock.hour, let minute = clock.minute, let second = clock.second,
              let first = calendar.date(bySettingHour: hour, minute: minute, second: second, of: day,
                                        matchingPolicy: .strict, repeatedTimePolicy: .first),
              calendar.isDate(first, inSameDayAs: day),
              first == calendar.date(bySettingHour: hour, minute: minute, second: second, of: day,
                                     matchingPolicy: .strict, repeatedTimePolicy: .last) else { throw Rule.clock }
        let seconds = original.timeIntervalSinceReferenceDate
        let instant = first.addingTimeInterval(seconds - seconds.rounded(.down))
        try PlanPolicy.validateDate(instant)
        return instant
    }

    func remoteDate(day: Date) throws -> Date {
        let target = try checkedDay(day)
        guard item.origin == .omniFocus, let remoteTime,
              item.remotePlan == PlanPolicy.calendar.startOfDay(for: remoteTime) else { throw Rule.clock }
        guard target != item.remotePlan else { throw Rule.remoteUnchanged }
        let instant = try Self.preservingTime(remoteTime, on: target, in: zone)
        if let due = item.due, instant > due { throw Rule.lateTime }
        try bounds.validate(day: target, clock: nil, due: item.due, zone: zone, exact: instant)
        return instant
    }

    @MainActor
    func saveLocal(day: Date, reason: String, store: PlanStore) throws {
        var updated = item
        updated.planned = try checkedLocalDay(day)
        try WeekSchedule.checkReason(reason)
        guard !reason.clean.isEmpty else { throw PlanArchivePolicy.reason }
        try store.checkRevision(version)
        try store.save(updated, replacing: item, reason: reason)
        PlanArchivePolicy.log.info("Gantt move saved locally \(self.id.uuidString, privacy: .public)")
    }

    @MainActor
    func remoteDraft(day: Date, store: PlanStore) throws -> OmniEditDraft {
        let instant = try remoteDate(day: day)
        try store.checkRevision(version)
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items, version: version)
        draft.values.planned = instant
        draft.ganttMove = self
        draft.ganttRescheduleMode = .planOnly
        PlanArchivePolicy.log.info("Gantt move prepared for verification \(self.id.uuidString, privacy: .public)")
        return draft
    }

    func remoteDueDate(day: Date) throws -> Date {
        try PlanPolicy.validateDate(day)
        guard zone == .current else { throw Rule.zoneChanged }
        guard let originalDue = item.due else { throw Rule.clock }
        let targetDay = PlanPolicy.calendar.startOfDay(for: day)
        guard !PlanPolicy.calendar.isDate(originalDue, inSameDayAs: targetDay) else { throw Rule.unchanged }
        let instant = try Self.preservingTime(originalDue, on: targetDay, in: zone)
        if item.origin != .omniFocus, let planned = item.planned {
            var updated = item
            updated.due = instant
            if updated.scheduleParts != nil {
                try bounds.validateParts(for: updated)
            } else {
                try bounds.validateTimeBlock(for: updated, day: planned, clock: updated.plannedClock, zone: zone)
            }
        }
        if let planned = remoteTime ?? item.planned, planned > instant { throw Rule.lateTime }
        if let deferred = bounds.deferred, instant < deferred { throw GanttDateBounds.tooEarly }
        return instant
    }

    func remoteShiftBoth(day: Date) throws -> (planned: Date, due: Date) {
        try PlanPolicy.validateDate(day)
        guard zone == .current else { throw Rule.zoneChanged }
        guard item.origin == .omniFocus, let remoteTime, let originalDue = item.due,
              item.remotePlan == PlanPolicy.calendar.startOfDay(for: remoteTime) else { throw Rule.clock }
        let calendar = PlanPolicy.calendar
        let targetDay = calendar.startOfDay(for: day)
        let delta = calendar.dateComponents([.day], from: calendar.startOfDay(for: remoteTime), to: targetDay).day ?? .zero
        guard delta != .zero else { throw Rule.unchanged }
        guard let targetDueDay = calendar.date(byAdding: .day, value: delta, to: calendar.startOfDay(for: originalDue)) else {
            throw PlanPolicy.invalid
        }
        let newPlan = try Self.preservingTime(remoteTime, on: targetDay, in: zone)
        let newDue = try Self.preservingTime(originalDue, on: targetDueDay, in: zone)
        guard newPlan <= newDue else { throw Rule.lateTime }
        try bounds.validate(day: targetDay, clock: nil, due: newDue, zone: zone, exact: newPlan)
        return (newPlan, newDue)
    }

    @MainActor
    func remoteDueDraft(day: Date, store: PlanStore) throws -> OmniEditDraft {
        let newDue = try remoteDueDate(day: day)
        try store.checkRevision(version)
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items, version: version)
        draft.values.due = newDue
        draft.ganttMove = self
        draft.ganttRescheduleMode = .dueOnly
        return draft
    }

    @MainActor
    func remoteShiftBothDraft(day: Date, store: PlanStore) throws -> OmniEditDraft {
        let shifted = try remoteShiftBoth(day: day)
        try store.checkRevision(version)
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items, version: version)
        draft.values.planned = shifted.planned
        draft.values.due = shifted.due
        draft.ganttMove = self
        draft.ganttRescheduleMode = .shiftBoth
        return draft
    }

    // Never commit an unchecked, stale or partial suggestion from an open sheet.
    @MainActor
    private func verifyCascade(_ changes: [(PlanItem, Date)], source: PlanItem, store: PlanStore,
                               plan: GanttCascadePlan?) throws {
        guard !changes.isEmpty else { return }
        guard let plan else { throw PlanArchivePolicy.stale }
        try plan.verify(changes, original: item, updated: source, version: version, store: store)
    }

    @MainActor
    func saveLocalDuration(days: Int, store: PlanStore, cascade: [(PlanItem, Date)] = [],
                           review: GanttCascadePlan? = nil) throws {
        guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
        guard PlanCapacitySettings.durationDaysRange.contains(days) else { throw PlanPolicy.invalid }
        try store.checkRevision(version)
        var updated = item
        updated.durationDays = days
        if updated.milestone == true { updated.milestone = nil }
        var batch: [(before: PlanItem, after: PlanItem, reason: String)] = [(item, updated, "")]
        try verifyCascade(cascade, source: updated, store: store, plan: review)
        for (succ, nextDay) in cascade {
            var nextSucc = succ
            nextSucc.planned = PlanPolicy.calendar.startOfDay(for: nextDay)
            batch.append((succ, nextSucc, GanttLagPolicy.reason))
        }
        try store.commitBatch(batch, version: version, checking: cascade.isEmpty ? nil : review?.lags)
    }

    @MainActor
    func saveLocalDue(day: Date, store: PlanStore) throws {
        guard item.origin != .omniFocus, let originalDue = item.due else { throw PlanArchivePolicy.remoteOnly }
        let newDue = try remoteDueDate(day: day)
        try store.checkRevision(version)
        var updated = item
        updated.due = newDue
        try store.save(updated, replacing: item)
        _ = originalDue
    }

    @MainActor
    func saveLocalShift(day: Date, syncDue: Bool, durationDays: Int?, reason: String,
                        store: PlanStore, cascade: [(PlanItem, Date)] = [],
                           review: GanttCascadePlan? = nil) throws {
        guard item.scheduleParts == nil else { throw PlanArchivePolicy.editParts }
        try PlanPolicy.validateDate(day)
        guard zone == .current else { throw Rule.zoneChanged }
        try WeekSchedule.checkReason(reason)
        guard !reason.clean.isEmpty else { throw PlanArchivePolicy.reason }
        let calendar = PlanPolicy.calendar
        let targetDay = calendar.startOfDay(for: day)
        guard let before = item.planned else { throw Rule.unavailable }
        let delta = calendar.dateComponents([.day], from: calendar.startOfDay(for: before), to: targetDay).day ?? .zero
        guard delta != .zero || durationDays != item.durationDays else { throw Rule.unchanged }

        var updated = item
        updated.planned = targetDay
        if let durationDays {
            guard PlanCapacitySettings.durationDaysRange.contains(durationDays) else { throw PlanPolicy.invalid }
            updated.durationDays = durationDays
        }
        if syncDue, item.origin != .omniFocus, let origDue = item.due, delta != .zero {
            guard let targetDueDay = calendar.date(byAdding: .day, value: delta, to: calendar.startOfDay(for: origDue)) else {
                throw PlanPolicy.invalid
            }
            updated.due = try Self.preservingTime(origDue, on: targetDueDay, in: zone)
        }
        try bounds.validateTimeBlock(for: updated, day: targetDay, clock: updated.plannedClock, zone: zone)

        var batch: [(before: PlanItem, after: PlanItem, reason: String)] = [(item, updated, reason)]
        try verifyCascade(cascade, source: updated, store: store, plan: review)
        for (succ, nextDay) in cascade {
            var nextSucc = succ
            nextSucc.planned = calendar.startOfDay(for: nextDay)
            batch.append((succ, nextSucc, GanttLagPolicy.reason))
        }
        try store.commitBatch(batch, version: version, checking: cascade.isEmpty ? nil : review?.lags)
    }
}
