import Foundation
import IsleCore

/// A reservation for one task. Its identity survives moves and edits. Completion,
/// actual minutes and estimate belong to the task and are never copied to a part.
struct PlanSchedulePart: Codable, Equatable, Identifiable, Sendable {
    static let maximumCount = 64
    static let minutesRange = 1...PlanClock.minutesPerDay

    let id: UUID
    var day: Date
    var clock: PlanClock
    var minutes: Int
    // A local day is stored as an absolute midnight. Capture its zone so the
    // archive remains valid when a later read happens in a different DST regime.
    fileprivate var sourceZone: String
    var schedulePinned: Bool? = nil

    init(id: UUID = UUID(), day: Date, clock: PlanClock, minutes: Int, schedulePinned: Bool? = nil) {
        self.id = id
        self.day = day
        self.clock = clock
        self.minutes = minutes
        self.sourceZone = PlanPolicy.calendar.timeZone.identifier
        self.schedulePinned = schedulePinned
    }

    func uses(_ zone: TimeZone) -> Bool { sourceZone == zone.identifier }

    /// A reviewed reservation is historical. Validate its original civil
    /// clock regardless of the device's current time zone or the new deadline.
    func reviewedInterval() throws -> DateInterval {
        try PlanPolicy.validateDate(day)
        guard schedulePinned != true, sourceZone.utf8.count <= PlanPolicy.maxFacet,
              let zone = TimeZone(identifier: sourceZone) else { throw PlanPolicy.invalid }
        var saved = PlanPolicy.calendar
        saved.timeZone = zone
        guard day == saved.startOfDay(for: day) else { throw PlanPolicy.invalid }
        return try interval(calendar: saved)
    }

    /// Keep a floating reservation on its saved civil date when travelling.
    /// Only display this date. A clock from another zone needs review before use.
    func displayDay(in calendar: Calendar) -> Date? {
        guard (try? PlanPolicy.validateDate(day)) != nil else { return nil }
        if uses(calendar.timeZone) { return day }
        guard sourceZone.utf8.count <= PlanPolicy.maxFacet, let source = TimeZone(identifier: sourceZone)
        else { return nil }
        var original = calendar
        original.timeZone = source
        let components = original.dateComponents([.year, .month, .day], from: day)
        guard let result = calendar.date(from: components),
              calendar.dateComponents([.year, .month, .day], from: result) == components else { return nil }
        return result
    }

    private var endMinute: Int? {
        guard (try? clock.validate()) != nil, Self.minutesRange.contains(minutes),
              minutes <= PlanClock.minutesPerDay - clock.totalMinutes else { return nil }
        return clock.totalMinutes + minutes
    }

    var endLabel: String {
        guard let endMinute else { return PartIssue.invalidLabel }
        return String(format: "%02d:%02d", endMinute / PlanClock.minutesPerHour,
                      endMinute % PlanClock.minutesPerHour)
    }

    /// Both endpoints must be unique local times. A block crossing a DST change
    /// would reserve a different number of elapsed minutes than the grid displays.
    func interval(calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval {
        try PlanPolicy.validateDate(day)
        guard let endMinute else { throw PartIssue.invalidTime }
        guard let civilDay = calendar.dateInterval(of: .day, for: day),
              let start = clock.exactDate(on: day, in: calendar.timeZone) else { throw PartIssue.invalidClock }
        // A half-open reservation can end at midnight, but cannot include any of the next day.
        let minute = endMinute % PlanClock.minutesPerDay
        let endClock = PlanClock(hour: minute / PlanClock.minutesPerHour, minute: minute % PlanClock.minutesPerHour)
        let endDay = endMinute == PlanClock.minutesPerDay ? civilDay.end : day
        guard let end = endClock.exactDate(on: endDay, in: calendar.timeZone),
              end <= civilDay.end,
              end.timeIntervalSince(start) == TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute
        else { throw PartIssue.invalidClock }
        return DateInterval(start: start, end: end)
    }
}

private enum PartIssue {
    static let invalidLabel = "—"
    static let invalidTime = Problem("每段需要有效的开始时刻和正数分钟，结束时间最晚为当天 24:00。")
    static let invalidClock = Problem("该时段的本地时间不存在、重复或跨越时区偏移变化，请调整起止时间。")
    static let count = Problem("每项任务最多安排 \(PlanSchedulePart.maximumCount) 段。")
    static let remote = Problem("OmniFocus 任务仅支持单段排期，分段排期适用于纸屿和 Markdown 任务。")
    static let incompatible = Problem("里程碑和跨日工期任务不能分段排期。")
    static let overlap = Problem("同一任务的排期时段不能重叠。")
    static let overBudget = Problem("各段的总时长不能超过任务估时。")
    static let overdue = Problem("分段结束时间不能晚于任务截止时间。")
}

extension PlanItem {
    /// The first part also appears in planned/plannedClock for legacy readers.
    /// Neither that mirror nor actual minutes add a second reservation.
    var scheduledPartMinutes: Int {
        guard let scheduleParts, scheduleParts.count <= PlanSchedulePart.maximumCount else { return .zero }
        var total = Int.zero
        for part in scheduleParts {
            guard PlanSchedulePart.minutesRange.contains(part.minutes) else { return .zero }
            total += part.minutes
        }
        return total
    }

    var remainingPartMinutes: Int? {
        guard let estimatedMinutes, PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) else { return nil }
        return max(.zero, estimatedMinutes - scheduledPartMinutes)
    }

    mutating func setScheduleParts(_ parts: [PlanSchedulePart]) throws {
        try setScheduleParts(parts, calendar: PlanPolicy.calendar)
    }

    mutating func setScheduleParts(_ parts: [PlanSchedulePart], calendar: Calendar) throws {
        guard origin != .omniFocus else { throw PartIssue.remote }
        guard localRepeat == nil else { throw LocalRepeatPolicy.invalid }
        guard parts.count <= PlanSchedulePart.maximumCount else { throw PartIssue.count }
        let sourceZone = calendar.timeZone.identifier
        var ordered = parts
        for index in ordered.indices {
            try PlanPolicy.validateDate(ordered[index].day)
            try ordered[index].clock.validate()
            ordered[index].day = calendar.startOfDay(for: ordered[index].day)
            ordered[index].sourceZone = sourceZone
        }
        ordered.sort { $0.day == $1.day ? $0.clock < $1.clock : $0.day < $1.day }
        var candidate = self
        // The editor carries an existing pin on its row even if another
        // reservation sorts before it. An explicit false releases that pin.
        if candidate.schedulePinned == true, !ordered.isEmpty, ordered.allSatisfy({ $0.schedulePinned == nil }) {
            ordered[ordered.startIndex].schedulePinned = true
        }
        for index in ordered.indices where ordered[index].schedulePinned == false {
            ordered[index].schedulePinned = nil
        }
        candidate.schedulePinned = nil
        candidate.scheduleParts = ordered.isEmpty ? nil : ordered
        candidate.planned = ordered.first?.day
        candidate.plannedClock = ordered.first?.clock
        try candidate.validateScheduleParts(calendar: calendar)
        self = candidate
    }

    /// Verify the saved wall clocks and deadline in the zone of the edit, never
    /// silently moving a task or rewriting the user's current calendar.
    func validateStoredParts() throws {
        guard let scheduleParts else { return }
        guard let first = scheduleParts.first, first.sourceZone.utf8.count <= PlanPolicy.maxFacet,
              let zone = TimeZone(identifier: first.sourceZone) else { throw PlanPolicy.invalid }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        try validateScheduleParts(calendar: calendar)
        guard scheduleParts.allSatisfy({ $0.day == calendar.startOfDay(for: $0.day) }) else { throw PlanPolicy.invalid }
    }

    func validateScheduleParts() throws {
        try validateScheduleParts(calendar: PlanPolicy.calendar)
    }

    private func validateScheduleParts(calendar: Calendar) throws {
        guard let scheduleParts else { return }
        guard origin != .omniFocus else { throw PartIssue.remote }
        guard scheduleParts.count <= PlanSchedulePart.maximumCount else { throw PartIssue.count }
        guard let first = scheduleParts.first, first.day == planned, first.clock == plannedClock else {
            throw PlanPolicy.invalid
        }
        guard milestone != true, durationDays == nil || durationDays == PlanCapacitySettings.durationDaysRange.lowerBound
        else { throw PartIssue.incompatible }
        try PlanPolicy.validateDate(due)
        var deadline = due
        if let due, PlanDeadline.isDateOnly(self, calendar: calendar) {
            guard let day = calendar.dateInterval(of: .day, for: due) else { throw PlanPolicy.invalid }
            deadline = day.end
        }
        var seen = Set<UUID>()
        var previousEnd: Date?
        var total = Int.zero
        for part in scheduleParts {
            guard part.sourceZone == first.sourceZone, seen.insert(part.id).inserted else { throw PlanPolicy.invalid }
            let span = try part.interval(calendar: calendar)
            if let previousEnd, span.start < previousEnd { throw PartIssue.overlap }
            if let deadline, span.end > deadline { throw PartIssue.overdue }
            previousEnd = span.end
            total += part.minutes
        }
        if let estimatedMinutes {
            guard PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) else { throw PlanPolicy.invalid }
            guard total <= estimatedMinutes else { throw PartIssue.overBudget }
        }
    }
}
