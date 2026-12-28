import Foundation
import IsleCore

extension SmartSlotPlan {
    var splitChoices: [Split] {
        let choices = options.mode == .split ? [balanced, split] : [split, balanced]
        return choices.compactMap { $0 }.filter(\.canCommit)
    }

    struct Choices {
        var singles = [DateInterval]()
        var early: Split?
        var balanced: Split?
        var explanation: String?
    }

    private enum Variant {
        static let targetDays = 3
        static let increment = 1
        static let closedWindow = "截止时间或后续任务已限定结束时间，当前没有可用排期范围。"
        static let noGap = "可排日期内没有可用空档。请核对每日容量、周末设置和忙碌时段。"
        static let unchanged = "仅原时段可用，没有其他满足条件的连续空档。"
        static func tooShort(_ minimum: Int) -> String {
            "至少安排 \(Rule.minimumParts) 段，每段不短于 \(PlanTimeModel.formatMinutes(minimum))。请缩短最短时长或选择连续。"
        }
        static func noSplit(_ minimum: Int) -> String {
            "无法分成至少 \(Rule.minimumParts) 段，每段需 \(PlanTimeModel.formatMinutes(minimum)) 以上。"
        }
        static func shortage(_ gap: Int, needed: Int) -> String {
            "计入每日容量后，最长连续空档为 \(PlanTimeModel.formatMinutes(gap))，需要 \(PlanTimeModel.formatMinutes(needed))。"
        }
    }

    static func choices(days: [GanttSlotPlan.Day], minutes: Int, reserved: Int, window: Window, now: Date,
                        excluding original: Date?, canSplit: Bool, options: SmartSlotOptions) throws -> Choices {
        guard window.end > window.start else { return Choices(explanation: Variant.closedWindow) }
        let preferred = try options.period.preferredDays(days)
        var result = Choices()
        let minimum = options.minimumMinutes ?? DayTimelineLayout.minBlockMinutes
        let continuous = try recommend(days, reserved: reserved, window: window, now: now, excluding: original)
        if options.mode != .split {
            let matches = try recommend(preferred, reserved: reserved, window: window, now: now, excluding: original)
            // Keep the earliest overall slot even if a later period is preferred.
            var seen = Set<Date>()
            var ranked = [DateInterval]()
            if let best = matches.first { ranked.append(best) }
            ranked.append(contentsOf: continuous)
            ranked.append(contentsOf: matches.dropFirst())
            result.singles = Array(ranked.filter { seen.insert($0.start).inserted }.prefix(GanttSlotPlan.resultLimit))
        }
        if canSplit && options.mode != .continuous {
            if options.mode == .split && minutes < minimum * Rule.minimumParts {
                return Choices(explanation: Variant.tooShort(minimum))
            }
            let early = try recommendSplit(days, minutes: minutes, window: window, earliestSingle: continuous.first)
            let strictMinimum = options.mode == .split ? minimum :
                (options.minimumMinutes ?? PlanSchedulePart.minutesRange.lowerBound)
            if let early, early.slots.allSatisfy({ $0.duration >= TimeInterval(strictMinimum) * GanttSlotPlan.secondsPerMinute }) {
                result.early = early
            }
            if minutes >= minimum * Rule.minimumParts {
                let target = try distribute(preferred, minutes: minutes, window: window, minimum: minimum)
                let balanced = try target ?? distribute(days, minutes: minutes, window: window, minimum: minimum)
                if balanced != result.early { result.balanced = balanced }
            }
            if result.balanced != nil && result.early?.canCommit == false { result.early = nil }
        }
        guard result.singles.isEmpty, result.early?.canCommit != true, result.balanced == nil else { return result }
        let longest = days.reduce(Int.zero) { previous, day in
            let longestGap = day.gaps.reduce(Int.zero) { current, gap in
                let start = max(gap.start, window.start), end = min(gap.end, window.end)
                let unit = GanttSlotPlan.secondsPerMinute
                let duration = floor(end.timeIntervalSinceReferenceDate / unit) - ceil(start.timeIntervalSinceReferenceDate / unit)
                return max(current, Int(duration))
            }
            return max(previous, min(longestGap, day.availableMinutes))
        }
        if longest == .zero {
            result.explanation = Variant.noGap
        } else if options.mode == .split {
            result.explanation = Variant.noSplit(minimum)
        } else if longest < reserved {
            result.explanation = Variant.shortage(longest, needed: reserved)
        } else if original != nil {
            result.explanation = Variant.unchanged
        }
        return result
    }

    private struct Pool {
        let rooms: [Room]
        let budget: Int
    }

    private struct Gain {
        let day: Int
        let rank: Int
        let minutes: Int
        static func largest(_ lhs: Self, _ rhs: Self) -> Bool {
            if lhs.minutes != rhs.minutes { return lhs.minutes > rhs.minutes }
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            return lhs.rank < rhs.rank
        }
    }

    /// Each day contributes its longest room first. Extra rooms on a day
    /// consume only the marginal capacity still available, never a second
    /// copy of the day's budget. Prefer several days even if a single gap fits.
    private static func distribute(_ days: [GanttSlotPlan.Day], minutes: Int, window: Window,
                                   minimum: Int) throws -> Split? {
        let limit = min(PlanSchedulePart.maximumCount, minutes / minimum)
        guard limit >= Rule.minimumParts else { return nil }
        var pools = [Pool](), gains = [Gain]()
        for day in days where day.availableMinutes >= minimum {
            try Task.checkCancellation()
            let rooms = try day.gaps.compactMap { gap -> Room? in
                try Task.checkCancellation()
                guard gap.duration >= TimeInterval(minimum) * GanttSlotPlan.secondsPerMinute,
                      let room = Room(gap, within: window), room.minutes >= minimum else { return nil }
                return room
            }.sorted(by: Room.longestFirst)
            let usable = Array(rooms.prefix(min(limit, day.availableMinutes / minimum)))
            guard !usable.isEmpty else { continue }
            let dayIndex = pools.count
            pools.append(Pool(rooms: usable, budget: day.availableMinutes))
            var total = Int.zero
            for (rank, room) in usable.enumerated() {
                let added = min(room.minutes, day.availableMinutes - total)
                gains.append(Gain(day: dayIndex, rank: rank, minutes: added))
                total += added
            }
        }
        guard gains.count >= Rule.minimumParts else { return nil }
        let initial = gains.filter { $0.rank == .zero }.prefix(min(limit, Variant.targetDays))
        let ranked = gains.sorted(by: Gain.largest)
        let firstDays = Set(initial.map(\.day))
        let alternatives = ranked.filter { $0.rank != .zero || !firstDays.contains($0.day) }
        // When the part limit is tight, early short days may block an otherwise
        // feasible plan. Retry using the globally largest marginal gains.
        func select(_ candidates: [Gain], count: Int) -> [Int: Int]? {
            var parts = [Int: Int]()
            var budget = Int.zero
            for (index, gain) in candidates.prefix(limit).enumerated() {
                parts[gain.day, default: .zero] += Variant.increment
                budget += gain.minutes
                if budget >= minutes && index + Variant.increment >= count { return parts }
            }
            return nil
        }
        let target = max(initial.count, Rule.minimumParts)
        guard let counts = select(Array(initial) + alternatives, count: target)
                ?? select(ranked, count: Rule.minimumParts) else { return nil }
        let indices = counts.keys.sorted()
        let budgets = indices.map { day -> Budget in
            let count = counts[day, default: .zero], pool = pools[day]
            let total = pool.rooms.prefix(count).reduce(Int.zero) { $0 + $1.minutes }
            return Budget(lower: count * minimum, upper: min(pool.budget, total))
        }
        guard let daily = allocate(minutes, across: budgets) else { return nil }
        var slots = [DateInterval]()
        for (day, total) in zip(indices, daily) {
            let rooms = pools[day].rooms.prefix(counts[day, default: .zero])
            let budgets = rooms.map { Budget(lower: minimum, upper: $0.minutes) }
            guard let parts = allocate(total, across: budgets) else { return nil }
            for (room, amount) in zip(rooms, parts) {
                slots.append(DateInterval(start: room.start, duration: TimeInterval(amount) * GanttSlotPlan.secondsPerMinute))
            }
        }
        return Split(slots: slots.sorted { $0.start < $1.start }, remainingMinutes: .zero)
    }

    private struct Budget {
        let lower: Int
        let upper: Int
    }

    /// Reserve every minimum first, then redistribute surplus evenly. A
    /// 90-minute day with two 60-minute gaps can still fit two 45-minute parts.
    private static func allocate(_ minutes: Int, across budgets: [Budget]) -> [Int]? {
        var amounts = budgets.map(\.lower)
        var remaining = minutes - amounts.reduce(.zero, +)
        guard remaining >= .zero else { return nil }
        while remaining > .zero {
            let open = budgets.indices.filter { amounts[$0] < budgets[$0].upper }
            guard !open.isEmpty else { return nil }
            let share = max(remaining / open.count, PlanSchedulePart.minutesRange.lowerBound)
            for index in open where remaining > .zero {
                let added = min(share, remaining, budgets[index].upper - amounts[index])
                amounts[index] += added
                remaining -= added
            }
        }
        return amounts
    }
}
