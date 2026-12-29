import Foundation
import IsleCore

/// One explicitly chosen elapsed reservation. A clock boundary can invalidate
/// the review, but can never choose an outcome or create a work record.
struct MissedPartReview: Identifiable, Sendable {
    enum Choice: Sendable {
        case skipped, partial(PlanWorkSpan?), completed, later
    }

    private enum Rule {
        static let unavailable = Problem("只能核对当天已结束、未固定的本地或 Markdown 任务时段。")
        static let changed = Problem("时区、日期或排期状态已变，请返回重新核对。")
        static let recorded = Problem("此段已有实际用时，不能标为未执行。可沿用已记用时，或在用时明细中先核对。")
        static let partial = Problem("请补录原时段内已实际投入的部分，起止不能相同或覆盖整段。")
        static let active = Problem("任务仍有正在经过的时段，请结束后再核对。")
        static func history(_ part: PlanSchedulePart, skipped: Bool) -> String {
            let outcome = skipped ? "未执行，已释放原时段" : "部分完成，已核对原时段"
            return "\(outcome) · \(WeekPolicy.key(part.day)) \(part.clock.label)–\(part.endLabel)（\(TimeZone.current.identifier)）"
        }
    }

    let id = UUID()
    let item: PlanItem
    let part: PlanSchedulePart
    let day: Date
    let interval: DateInterval
    let version: UUID
    let reference: Date
    let existingSeconds: Int
    let hasRecordedTime: Bool
    private let firstBoundary: Date?

    init(item: PlanItem, partID: UUID, day: Date, version: UUID, now: Date) throws {
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(now)
        try item.validate()
        guard item.isUnfinished, item.origin != .omniFocus, let parts = item.scheduleParts,
              let selected = parts.first(where: { $0.id == partID }), selected.schedulePinned != true,
              PlanPolicy.calendar.isDate(selected.day, inSameDayAs: day) else { throw Rule.unavailable }
        guard selected.uses(.current) else { throw PlanPartsEditorDraft.zoneChanged }
        let slot = try selected.interval()
        guard slot.end <= now else { throw Rule.unavailable }
        let work = try PlanRemainder(item: item, now: now)
        guard !work.active else { throw Rule.active }
        self.item = item
        self.part = selected
        self.day = selected.day
        self.interval = slot
        self.version = version
        self.reference = now
        self.firstBoundary = work.firstBoundary
        self.existingSeconds = item.workLog?.seconds(in: slot) ?? .zero
        // Even a subsecond focus fragment that rounds down is real evidence.
        self.hasRecordedTime = item.workLog?.sessions.contains { session in
            session.spans.contains { $0.start < slot.end && $0.end > slot.start }
        } == true
    }

    func applying(_ choice: Choice, now: Date) throws -> PlanItem {
        try PlanPolicy.validateDate(now)
        guard part.uses(.current), reference <= now, PlanPolicy.calendar.isDate(reference, inSameDayAs: now),
              firstBoundary.map({ now < $0 }) ?? true else { throw Rule.changed }
        switch choice {
        case .later:
            return item
        case .completed:
            let updated = try PlanWorkflow.updating(item, status: .done, now: now)
            try updated.validate()
            return updated
        case .skipped:
            guard !hasRecordedTime else { throw Rule.recorded }
            return try releasing(skipped: true, session: nil, now: now)
        case .partial(let added):
            var session: PlanWorkSession?
            if let added {
                try added.validate()
                guard added.start >= interval.start, added.end <= interval.end else { throw Rule.partial }
                session = .init(kind: .manual, spans: [added])
            } else if existingSeconds == .zero {
                throw Rule.partial
            }
            let total = existingSeconds + (session?.seconds ?? .zero)
            guard total > .zero, total < part.minutes * PlanWorkPolicy.secondsPerMinute else { throw Rule.partial }
            return try releasing(skipped: false, session: session, now: now)
        }
    }

    private func releasing(skipped: Bool, session: PlanWorkSession?, now: Date) throws -> PlanItem {
        guard let parts = item.scheduleParts else { throw Rule.unavailable }
        let retained = parts.filter { $0.id != part.id }
        var revised = item
        try revised.setScheduleParts(retained)
        guard (revised.scheduleParts ?? []) == retained else { throw Rule.changed }
        let history = Rule.history(part, skipped: skipped)
        let saved = try PlanProgressRequest(item: revised, version: version)
            .applying(summary: skipped ? "" : history, next: skipped ? history : "",
                      session: session, editing: nil, now: now, reviewedPart: part)
        try saved.validate()
        return saved
    }
}
