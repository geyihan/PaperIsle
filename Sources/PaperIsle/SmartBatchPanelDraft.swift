import Foundation
import IsleCore

/// Snapshot only the tasks shown by the initiating view. Availability is checked
/// against the entire store, never just this list. A draft does not own any work logs.
struct SmartBatchInput: Identifiable, Sendable {
    enum Source: String, Sendable {
        case backlog = "批量智能排期"
        case evening = "智能顺延"
        case remainder = "补排剩余时长"
        case nextSession = "安排下次"
        case nextWeek = "安排到下周"
    }

    let id = UUID()
    let zone = TimeZone.current
    let source: Source
    let day: Date
    let version: UUID
    let omniEnabled: Bool
    let items: [PlanItem]
    let remoteIDs: Set<UUID>

    let placement: Date?
    let reference: Date
    let settings: PlanCapacitySettings
    var usesRemainder: Bool { source == .remainder || source == .nextWeek || source == .nextSession }

    init(source: Source, day: Date, version: UUID, omniEnabled: Bool, items: [PlanItem],
         placement: Date? = nil, now: Date = .now, settings: PlanCapacitySettings = .init()) {
        self.settings = settings
        self.placement = placement
        self.reference = now
        self.source = source
        self.day = day
        self.version = version
        self.omniEnabled = omniEnabled
        self.items = items
        self.remoteIDs = Set(items.lazy.filter { $0.origin == .omniFocus }.map(\.id))
    }

    enum Note {
        static let otherZone = "原排期时区不同，请在原时区核对后补排"
        static let fixed = "整项排期已固定"
        static let remainingLimit = Problem("本次安排不能超过扣除实际用时后的剩余估时。")
        static let existing = "已安排到下周或更晚，保留原排期"
        static let started = "此段进行中，结束后再核对"
        static let preserved = "未来时段已覆盖剩余估时"
        static let invalid = "请先核对任务的估时或排期"
        static let unavailable = "此任务不能通过当前入口改期"
        static let expired = Problem("目标周已结束，无法向过去补排。")
        static let elapsed = Problem("原有时段已开始或结束，请返回重新核对剩余时长。")
        static let needsMinutes = Problem("请填写仍需投入的分钟数，包含未来已排时长。")
    }

    /// Disabled rows remain visible so a following-week reservation does not
    /// look like a lost task. Only selectable live rows enter the request.
    func exclusion(_ item: PlanItem) -> String? {
        guard item.isUnfinished, item.origin != .omniFocus || omniEnabled else { return Note.unavailable }
        if item.schedulePinned == true { return Note.fixed }
        if source == .nextSession {
            guard item.origin != .omniFocus, item.scheduleParts == nil, item.actualSeconds > .zero,
                  let step = PlanNextStep(item: item, now: reference, settings: settings), step.action == .schedule else {
                return Note.unavailable
            }
        }
        if item.scheduleParts != nil {
            guard usesRemainder, item.origin != .omniFocus else { return Note.unavailable }
            if let first = item.scheduleParts?.first, !first.uses(zone) { return Note.otherZone }
            guard let detail = try? PlanRemainder(item: item, now: reference) else { return Note.invalid }
            if detail.active { return Note.started }
            if detail.gapMinutes == .zero, detail.futureMinutes > .zero { return Note.preserved }
        } else {
            if source == .remainder { return Note.unavailable }
            if source == .nextWeek, let planned = item.planned, planned >= day { return Note.existing }
        }
        return nil
    }

    func initialSelection(_ item: PlanItem) -> Bool {
        guard exclusion(item) == nil else { return false }
        guard usesRemainder else { return true }
        if item.origin == .omniFocus { return item.actualSeconds == .zero }
        guard let projection = try? PlanRemainder(item: item, now: reference) else { return false }
        if let gap = projection.gapMinutes { return gap > .zero }
        return item.scheduleParts == nil && item.actualSeconds == .zero
    }

    /// A successful refresh must not silently grow the gap while a previously
    /// reserved block is passing on the clock. Reopen with a new reference.
    func checkTime(for request: SmartBatchRequest, at now: Date) throws {
        guard usesRemainder else { return }
        try PlanPolicy.validateDate(now)
        guard now >= reference, zone == .current, request.version == version,
              PlanPolicy.calendar.isDate(reference, inSameDayAs: now) else { throw WeekContinuation.changed }
        for item in items where request.remaining[item.id] != nil {
            try Task.checkCancellation()
            let previous = try PlanRemainder(item: item, now: reference)
            guard previous.firstBoundary.map({ $0 > now }) ?? true else { throw Note.elapsed }
        }
    }

    func endExclusive() throws -> Date? {
        guard source == .nextWeek else { return nil }
        let calendar = PlanPolicy.calendar
        guard let week = calendar.dateInterval(of: .weekOfYear, for: day),
              week.start == day, week.end > reference else { throw Note.expired }
        return week.end
    }

    static func movable(_ item: PlanItem) -> Bool {
        item.isUnfinished && item.scheduleParts == nil && item.schedulePinned != true
    }
}

struct SmartBatchPanelDraft: Equatable, Sendable {
    private static let selectionProbe = SmartBatchRequest.maximumCount + 1
    private static let digits = String(PlanCapacitySettings.estimatedRange.upperBound).count
    static let invalid = Problem("本次时长须填写正整数分钟，不能超过任务估时或允许的时长上限。")
    private(set) var selected: Set<UUID>
    // Missing means use the saved estimate/default. Empty means an incomplete edit.
    var durations = [UUID: String]()
    var weekends = false

    init(items: [PlanItem]) {
        selected = items.count <= SmartBatchRequest.maximumCount ? Set(items.map(\.id)) : []
    }

    init(input: SmartBatchInput, selectFirst: Bool = false) {
        let limit = SmartBatchRequest.maximumCount
        let candidates = input.items.lazy.filter(input.initialSelection)
        self.init(items: Array(candidates.prefix(selectFirst ? limit : Self.selectionProbe)))
        weekends = input.placement.map(PlanPolicy.calendar.isDateInWeekend) ?? false
    }

    mutating func select(_ id: UUID, checked: Bool) {
        if !checked {
            selected.remove(id)
            durations.removeValue(forKey: id)
        } else if selected.count < SmartBatchRequest.maximumCount {
            selected.insert(id)
        }
    }

    /// A suggestion is only used after the person chooses to edit this
    /// reservation. Actual effort never implicitly completes or shortens a task.
    static func suggestion(for item: PlanItem, fallback: Int) -> Int {
        guard let estimate = item.estimatedMinutes,
              PlanCapacitySettings.estimatedRange.contains(estimate) else { return fallback }
        let spent = item.actualSeconds / PlanWorkPolicy.secondsPerMinute
        return spent < estimate ? estimate - spent : estimate
    }

    static func minutes(_ text: String, for item: PlanItem, allowingParts: Bool = false) -> Int? {
        guard item.origin != .omniFocus, item.isUnfinished, item.schedulePinned != true,
              allowingParts || item.scheduleParts == nil,
              text.utf8.count <= digits, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(text), PlanCapacitySettings.estimatedRange.contains(value),
              value <= (item.estimatedMinutes ?? PlanCapacitySettings.estimatedRange.upperBound) else { return nil }
        return value
    }

    func request(for input: SmartBatchInput) throws -> SmartBatchRequest {
        guard input.zone == .current, !selected.isEmpty, selected.count <= SmartBatchRequest.maximumCount,
              input.items.count <= PlanPolicy.maxItems, durations.keys.allSatisfy(selected.contains) else {
            throw PlanArchivePolicy.stale
        }
        try PlanPolicy.validateDate(input.day)
        try PlanPolicy.validateDate(input.reference)
        guard input.placement == nil || input.source == .remainder else { throw PlanPolicy.invalid }
        var remaining = selected
        var confirmations = [UUID: Int]()
        var minutes = [UUID: Int]()
        for item in input.items where selected.contains(item.id) {
            try Task.checkCancellation()
            try item.validate()
            guard remaining.remove(item.id) != nil, input.exclusion(item) == nil else { throw PlanArchivePolicy.stale }
            var value: Int?
            if let text = durations[item.id] {
                guard let parsed = Self.minutes(text, for: item, allowingParts: input.usesRemainder) else { throw Self.invalid }
                value = parsed
            } else if input.usesRemainder, item.origin != .omniFocus,
                      item.scheduleParts != nil || item.actualSeconds > .zero {
                let task = try PlanRemainder(item: item, now: input.reference)
                guard let amount = task.remainingMinutes, amount > .zero else { throw SmartBatchInput.Note.needsMinutes }
                value = amount
            }
            if input.source == .nextSession, let value,
               let remaining = try PlanRemainder(item: item, now: input.reference).remainingMinutes,
               value > remaining { throw SmartBatchInput.Note.remainingLimit }
            if item.scheduleParts != nil {
                guard let value else { throw SmartBatchInput.Note.needsMinutes }
                confirmations[item.id] = value
            } else {
                minutes[item.id] = value
            }
        }
        guard remaining.isEmpty else { throw PlanArchivePolicy.stale }
        return try SmartBatchRequest(day: input.day, version: input.version, selected: selected,
                                     endExclusive: input.endExclusive(), minutes: minutes,
                                     remaining: confirmations, placement: input.placement)
    }
}
