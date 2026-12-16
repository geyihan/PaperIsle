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

        func canMove(_ item: PlanItem) -> Bool {
            guard item.status == .todo || item.status == .doing, !item.missing,
                  item.planned != nil, item.moves.count < PlanPolicy.maxMoves else { return false }
            guard item.origin == .omniFocus else { return !localParents.contains(item.id) }
            guard let id = item.remoteID else { return false }
            return external.allows(item) && external.marker(item) == nil && !external.belongsToSeries(id)
        }
    }

    let id = UUID()
    let item: PlanItem
    let target: Date
    let version: UUID
    let zone: TimeZone
    let remoteTime: Date?

    @MainActor
    init(item: PlanItem, target: Date, version: UUID, store: PlanStore) throws {
        try PlanPolicy.validateDate(target)
        try item.validate()
        guard store.issue == nil else { throw PlanArchivePolicy.unavailable }
        guard store.generation == version, store.items.contains(item) else { throw PlanArchivePolicy.stale }
        guard item.moves.count < PlanPolicy.maxMoves else { throw PlanArchivePolicy.historyFull }
        guard Access(catalog: store.catalog, items: store.items).canMove(item) else { throw Rule.unavailable }
        self.item = item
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

    func validate(day: Date, remote: Bool) throws {
        if remote { _ = try remoteDate(day: day) }
        else { _ = try checkedDay(day) }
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
        return instant
    }

    @MainActor
    func saveLocal(day: Date, reason: String, store: PlanStore) throws {
        var updated = item
        updated.planned = try checkedDay(day)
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
        PlanArchivePolicy.log.info("Gantt move prepared for verification \(self.id.uuidString, privacy: .public)")
        return draft
    }
}
