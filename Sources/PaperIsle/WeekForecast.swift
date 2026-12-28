import Foundation

/// The caller first restricts observations to one visible series. An estimate
/// is a planning aid, never a proxy for unrecorded sessions.
enum WeekForecast {
    private enum Policy {
        static let minimum = 3, recent = 8
        static let numerator = 3, denominator = 4
        static let pair = 2, unit = 1
    }

    struct Observation: Sendable {
        let id: UUID
        let completed: Date
        let estimate: Int?
        let seconds: Int
    }

    struct Result: Equatable, Sendable {
        let sampleCount, medianMinutes, overCount, underCount: Int
        let suggestedMinutes: Int?
    }

    /// Twice the median avoids rounding the midpoint of an even sample.
    private static func doubledMedian(_ values: [Int]) -> Int {
        guard !values.isEmpty else { return .zero }
        let sorted = values.sorted()
        return sorted[(sorted.count - Policy.unit) / Policy.pair] + sorted[sorted.count / Policy.pair]
    }

    static func analyze(_ observations: [Observation], before end: Date) throws -> Result? {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(end)
        guard observations.count <= PlanPolicy.maxItems else { throw PlanPolicy.invalid }
        var seen = Set<UUID>()
        var usable = [Observation]()
        for sample in observations {
            try Task.checkCancellation()
            try PlanPolicy.validateDate(sample.completed)
            guard seen.insert(sample.id).inserted,
                  sample.estimate.map(PlanCapacitySettings.estimatedRange.contains) ?? true,
                  (.zero...PlanWorkPolicy.maxSeconds).contains(sample.seconds) else { throw PlanPolicy.invalid }
            if sample.completed < end && sample.seconds > .zero && sample.estimate != nil { usable.append(sample) }
        }
        guard usable.count >= Policy.minimum else { return nil }
        let recent = usable.sorted {
            $0.completed == $1.completed ? $0.id.uuidString < $1.id.uuidString : $0.completed > $1.completed
        }.prefix(Policy.recent)
        let unit = PlanWorkPolicy.secondsPerMinute
        let estimates = recent.compactMap(\.estimate).map { $0 * unit }
        let actual = recent.map(\.seconds)
        let over = zip(actual, estimates).filter(>).count
        let under = zip(actual, estimates).filter(<).count
        let median = doubledMedian(actual)
        let divisor = Policy.pair * unit
        let minutes = (median + divisor - Policy.unit) / divisor
        let recommend = over * Policy.denominator >= actual.count * Policy.numerator &&
            median > doubledMedian(estimates) && PlanCapacitySettings.estimatedRange.contains(minutes)
        return Result(sampleCount: actual.count, medianMinutes: minutes, overCount: over, underCount: under,
                      suggestedMinutes: recommend ? minutes : nil)
    }
}
