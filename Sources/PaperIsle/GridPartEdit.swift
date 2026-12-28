import Foundation
import IsleCore
import OSLog

/// A pointer may change one reservation only. Keep its UUID separate from the
/// task ID and its length separate from the estimate edited by ordinary blocks.
struct GridPartEdit {
    private enum Rule {
        static let reordered = Problem("调整后会改变分段顺序，请在任务详情中核对各段。")
        static let zoneChanged = Problem("原排期的时区已变化，请在分段排期中重新核对。")
        static let reason = "时间网格调整分段"
        static let summary = "已调整当前分段，其他时段与实际用时不变。"
    }

    let parts: [PlanSchedulePart]
    let moved: PlanSchedulePart

    init(original: PlanItem, id: UUID, day: Date, clock: PlanClock, duration: Int? = nil,
         bounds: GanttDateBounds = .init()) throws {
        let calendar = PlanPolicy.calendar
        try PlanPolicy.validateDate(day)
        try clock.validate()
        guard day == calendar.startOfDay(for: day), original.isUnfinished, original.origin != .omniFocus,
              let baseline = original.scheduleParts, baseline.count <= PlanSchedulePart.maximumCount,
              let index = baseline.firstIndex(where: { $0.id == id }) else { throw PlanArchivePolicy.stale }
        try original.validateStoredParts()
        var next = baseline
        next[index].day = day
        next[index].clock = clock
        if let duration {
            guard PlanSchedulePart.minutesRange.contains(duration) else { throw PlanPolicy.invalid }
            next[index].minutes = duration
        }
        var projected = original
        try projected.setScheduleParts(next)
        guard let checked = projected.scheduleParts, checked.map(\.id) == baseline.map(\.id)
        else { throw Rule.reordered }
        // setScheduleParts normalizes every row. A quick gesture must never
        // reinterpret the rest of an old schedule in a new time zone.
        guard checked == next else { throw Rule.zoneChanged }
        try bounds.validateParts(for: projected)
        parts = checked
        moved = checked[index]
    }

    init(_ proposal: DayTimelineTimeProposal, bounds: GanttDateBounds = .init()) throws {
        guard let partID = proposal.partID, let clock = proposal.targetClock,
              proposal.targetEstimatedMinutes == nil, proposal.checkedLags == nil,
              proposal.partZone == .current else { throw PlanArchivePolicy.stale }
        try self.init(original: proposal.item, id: partID, day: proposal.targetDay, clock: clock,
                      duration: proposal.partMinutes, bounds: bounds)
    }

    /// The dragged wall clock and the resized length are the starting point
    /// for alternatives. Keep the unmodified original for revision checks.
    static func alternative(_ proposal: DayTimelineTimeProposal) throws -> SmartSlotRequest {
        let edit = try Self(proposal)
        return SmartSlotRequest(item: proposal.item, day: edit.moved.day, version: proposal.version,
                                minutes: edit.moved.minutes, after: edit.moved.clock, partID: edit.moved.id)
    }

    static func draft(for suggestion: SmartSlotRequest, settings: PlanCapacitySettings) throws -> PlanPartsEditorDraft {
        guard suggestion.zone == .current, let id = suggestion.partID, let clock = suggestion.after,
              let minutes = suggestion.minutes else { throw PlanArchivePolicy.stale }
        let edit = try Self(original: suggestion.item, id: id, day: suggestion.day, clock: clock,
                            duration: minutes)
        var draft = try PlanPartsEditorDraft(suggestion.item, version: suggestion.version, settings: settings)
        guard let index = draft.rows.firstIndex(where: { $0.id == id }) else { throw PlanArchivePolicy.stale }
        draft.rows[index] = .init(edit.moved)
        if draft.changed { draft.suggestionAnchor = edit.moved }
        return draft
    }

    @MainActor static func commit(_ proposal: DayTimelineTimeProposal, store: PlanStore) throws -> PlanItem {
        let change = try Self(proposal)
        return try store.saveScheduleParts(change.parts, for: proposal.item, version: proposal.version,
                                           reason: Rule.reason)
    }

    static var feedback: String { Rule.summary }
}

extension PlanCenter {
    func toggleGridPin(_ item: PlanItem, partID: UUID?, version: UUID) {
        perform {
            guard !entering, !importing, !writes.busy, !calendarSync.busy, !inspector.dirty, dialog == nil,
                  meetingConfirmation == nil, pendingTimeCheck == nil, store.issue == nil,
                  version == store.generation else { throw PlanArchivePolicy.stale }
            try store.toggleSchedulePin(item, partID: partID, version: version)
            inspector.refresh(model: model)
        }
    }

    func applyGridPart(_ proposal: DayTimelineTimeProposal) {
        perform {
            guard !entering, !calendarSync.busy, !inspector.dirty else { throw PlanArchivePolicy.stale }
            let saved = try GridPartEdit.commit(proposal, store: store)
            inspector.refresh(model: model)
            createdID = saved.id
            feedback = GridPartEdit.feedback
        }
    }
}
