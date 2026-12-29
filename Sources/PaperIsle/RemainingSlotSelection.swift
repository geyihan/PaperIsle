import Foundation
import IsleCore

/// The caller has already computed one day per civil date and charged the
/// existing segments. A drag and an automated search share final validation.
enum RemainingSlotSelection {
    private enum Rule {
        static let closedWindow = Problem("截止、依赖或首段限制后没有可补排的时间。")
        static let placementUnavailable = Problem("指定时段无法完整放入空档，请核对占用、可用时段和当日余量。")
        static let unavailable = Problem("限定日期内无法完整排入剩余时长，请调整本次时长或可用时段。")
        static func tooManyParts(_ limit: Int) -> Problem {
            Problem("可补排的分段数量不足，最多还能添加 \(limit) 段。")
        }
    }

    static func slots(days: [GanttSlotPlan.Day], minutes: Int, window: SmartSlotPlan.Window, now: Date,
                      options: SmartSlotOptions, availableParts: Int, placement: Date?) throws -> [DateInterval] {
        try Task.checkCancellation()
        guard PlanCapacitySettings.estimatedRange.contains(minutes),
              availableParts > .zero, availableParts <= PlanSchedulePart.maximumCount
        else { throw PlanPolicy.invalid }
        try options.validate()
        try PlanPolicy.validateDate(window.start)
        try PlanPolicy.validateDate(window.end)
        try PlanPolicy.validateDate(now)
        guard window.end > max(window.start, now) else { throw Rule.closedWindow }
        let selected: [DateInterval]
        if let placement {
            try PlanPolicy.validateDate(placement)
            let duration = TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute
            selected = [DateInterval(start: placement, duration: duration)]
        } else {
            let choices = try SmartSlotPlan.choices(days: days, minutes: minutes, reserved: minutes, window: window,
                                                   now: now, excluding: nil, canSplit: true, options: options)
            if let single = choices.singles.first {
                selected = [single]
            } else {
                let choicesByMode = options.mode == .split ? [choices.balanced, choices.early] : [choices.early, choices.balanced]
                let complete = choicesByMode.compactMap { $0 }.filter(\.canCommit)
                guard let split = complete.first(where: { $0.slots.count <= availableParts }) else {
                    if !complete.isEmpty { throw Rule.tooManyParts(availableParts) }
                    throw choices.explanation.map { Problem($0) } ?? Rule.unavailable
                }
                selected = split.slots
            }
        }

        // Only complete, non-overlapping minute reservations can be committed.
        // A day's budget is shared by all its gaps, including disjoint ones.
        let error = placement == nil ? Rule.unavailable : Rule.placementUnavailable
        var used = [Int: Int]()
        var finished = max(now, window.start)
        var unplaced = minutes
        for slot in selected {
            try Task.checkCancellation()
            guard slot.start >= finished, slot.end <= window.end,
                  let length = Int(exactly: slot.duration / GanttSlotPlan.secondsPerMinute),
                  PlanSchedulePart.minutesRange.contains(length), length <= unplaced,
                  let clock = PlanClock(date: slot.start),
                  let index = days.firstIndex(where: { day in
                      day.gaps.contains { $0.start <= slot.start && slot.end <= $0.end }
                  }) else { throw error }
            let part = PlanSchedulePart(day: PlanPolicy.calendar.startOfDay(for: slot.start), clock: clock, minutes: length)
            used[index, default: .zero] += length
            guard try part.interval() == slot, used[index, default: .zero] <= days[index].availableMinutes else { throw error }
            unplaced -= length
            finished = slot.end
        }
        guard unplaced == .zero else { throw error }
        return selected
    }
}
