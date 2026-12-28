import Foundation
import IsleCore

/// Editing a reservation never updates the task's estimate or its time log.
/// Keep typed minutes as text until validated so an empty field cannot silently
/// save the previous number. A row's UUID also survives sorting and splitting.
struct PlanPartsEditorDraft: Identifiable, Equatable {
    struct Row: Identifiable, Equatable {
        let id: UUID
        var day: Date
        var clock: PlanClock
        var duration: String

        init(_ part: PlanSchedulePart) {
            id = part.id
            day = part.day
            clock = part.clock
            duration = String(part.minutes)
        }

        var part: PlanSchedulePart? {
            guard duration.utf8.count <= Self.maxDigits,
                  duration.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let minutes = Int(duration), PlanSchedulePart.minutesRange.contains(minutes),
                  (try? clock.validate()) != nil, (try? PlanPolicy.validateDate(day)) != nil else { return nil }
            return PlanSchedulePart(id: id, day: day, clock: clock, minutes: minutes)
        }

        private static let maxDigits = String(PlanSchedulePart.minutesRange.upperBound).count
    }

    static let invalid = Problem("每段请输入 1 至 \(PlanSchedulePart.minutesRange.upperBound) 的整数分钟。")
    private static let halves = 2
    private static let full = Problem("已达到分段数量或估时上限。")

    let id = UUID()
    let original: PlanItem
    let version: UUID
    let zone = TimeZone.current
    let settings: PlanCapacitySettings
    private let baseline: [Row]
    var rows: [Row]
    var reason = ""

    static func allows(_ item: PlanItem, settings: PlanCapacitySettings) -> Bool {
        guard item.isUnfinished, item.origin == .local || item.origin == .markdown else { return false }
        return item.scheduleParts != nil || (!GanttScheduleSpan.isMilestone(item, settings: settings) &&
            (item.durationDays ?? PlanCapacitySettings.durationDaysRange.lowerBound) ==
                PlanCapacitySettings.durationDaysRange.lowerBound)
    }

    init(_ original: PlanItem, version: UUID, settings: PlanCapacitySettings, now: Date = .now) throws {
        try original.validate()
        try settings.validate()
        guard Self.allows(original, settings: settings) else { throw PlanPolicy.invalid }
        self.original = original
        self.version = version
        self.settings = settings
        if let parts = original.scheduleParts {
            baseline = parts.map(Row.init)
        } else {
            let first = try Self.next(after: nil, original: original, settings: settings,
                                      remaining: original.estimatedMinutes, now: now)
            baseline = [Row(first)]
        }
        rows = baseline
    }

    var dirty: Bool { rows != baseline || !reason.isEmpty }
    var changed: Bool { original.scheduleParts == nil ? !rows.isEmpty : rows != baseline }
    var needsReason: Bool {
        guard let before = original.planned, changed else { return false }
        guard let after = rows.map(\.day).min() else { return true }
        return !PlanPolicy.calendar.isDate(before, inSameDayAs: after)
    }

    var minutes: Int? {
        guard rows.count <= PlanSchedulePart.maximumCount else { return nil }
        var total = Int.zero
        for row in rows {
            guard let part = row.part else { return nil }
            total += part.minutes
        }
        return total
    }

    var canAdd: Bool {
        guard rows.count < PlanSchedulePart.maximumCount, let minutes else { return false }
        return original.estimatedMinutes.map { minutes < $0 } ?? true
    }

    var outsideWindow: Bool {
        rows.contains { row in
            guard let part = row.part else { return false }
            return !settings.windows(on: part.day).contains { window in
                window.start <= part.clock && part.clock.totalMinutes + part.minutes <= window.end.totalMinutes
            }
        }
    }

    mutating func add(now: Date = .now) throws {
        guard canAdd, let minutes else { throw Self.full }
        let latest = try rows.map { row -> Date in
            guard let part = row.part else { throw Self.invalid }
            return try part.interval().end
        }.max()
        let next = try Self.next(after: latest, original: original, settings: settings,
                                 remaining: original.estimatedMinutes.map { $0 - minutes }, now: now)
        rows.append(Row(next))
    }

    mutating func split(_ id: UUID) throws {
        guard rows.count < PlanSchedulePart.maximumCount else { throw Self.full }
        guard let index = rows.firstIndex(where: { $0.id == id }),
              var left = rows[index].part, left.minutes >= Self.halves else { throw Self.invalid }
        _ = try left.interval()
        let tail = left.minutes / Self.halves
        left.minutes -= tail
        let next = left.clock.totalMinutes + left.minutes
        let clock = PlanClock(hour: next / PlanClock.minutesPerHour, minute: next % PlanClock.minutesPerHour)
        let right = PlanSchedulePart(day: left.day, clock: clock, minutes: tail)
        _ = try left.interval()
        _ = try right.interval()
        rows.replaceSubrange(index...index, with: [Row(left), Row(right)])
    }

    func checkedParts() throws -> [PlanSchedulePart] {
        guard changed, rows.count <= PlanSchedulePart.maximumCount else { throw PlanPolicy.invalid }
        if needsReason {
            guard !reason.clean.isEmpty, reason.count <= PlanPolicy.maxReason,
                  reason.rangeOfCharacter(from: PlanPolicy.singleLine) == nil else { throw PlanArchivePolicy.reason }
        }
        var candidate = original
        try candidate.setScheduleParts(rows.map {
            guard let part = $0.part else { throw Self.invalid }
            return part
        })
        return candidate.scheduleParts ?? []
    }

    private static func next(after latest: Date?, original: PlanItem, settings: PlanCapacitySettings,
                             remaining: Int?, now: Date) throws -> PlanSchedulePart {
        let anchor = latest ?? original.planned ?? now
        try PlanPolicy.validateDate(anchor)
        let day = PlanPolicy.calendar.startOfDay(for: anchor)
        let windows = settings.windows(on: day)
        let start: PlanClock
        let duration: Int
        if latest == nil, let existing = original.plannedClock {
            start = existing
            duration = remaining ?? settings.defaultBlockMinutes
        } else {
            let earliest = latest.flatMap { PlanClock(date: $0) }
            let window = windows.first { slot in earliest.map { $0 < slot.end } ?? true }
            let preferred = window?.start ?? earliest ?? settings.workdayStart
            start = max(earliest ?? preferred, preferred)
            let length = window.map { $0.end.totalMinutes - start.totalMinutes } ?? settings.defaultBlockMinutes
            duration = min(settings.defaultBlockMinutes, length, remaining ?? settings.defaultBlockMinutes)
        }
        return PlanSchedulePart(day: day, clock: start, minutes: min(duration, PlanClock.minutesPerDay - start.totalMinutes))
    }
}
