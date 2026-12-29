import Foundation
import IsleCore

/// The task holds the only work log. Its first scheduled day is a mirror,
/// not an additional segment. At the start instant a block is already active.
struct PlanRemainder: Equatable, Sendable {
    let futureMinutes: Int
    let actualSeconds: Int
    let remainingMinutes: Int?
    let gapMinutes: Int?
    let active: Bool
    let firstBoundary: Date?

    init(item: PlanItem, now: Date, calendar: Calendar = PlanPolicy.calendar) throws {
        try PlanPolicy.validateDate(now)
        try item.validate()

        let actualSeconds = item.actualSeconds
        guard actualSeconds >= .zero else {
            throw PlanPolicy.invalid
        }

        var futureMinutes = Int.zero
        var active = false
        var previousEnd: Date?

        var boundary: Date?
        for part in item.scheduleParts ?? [] {
            let span = try part.interval(calendar: calendar)
            guard span.end > span.start else {
                throw PlanPolicy.invalid
            }
            if let previousEnd, span.start < previousEnd {
                throw PlanPolicy.invalid
            }
            previousEnd = span.end
            if boundary == nil, span.end > now {
                boundary = span.start > now ? span.start : span.end
            }

            if span.start <= now && now < span.end {
                active = true
            }
            if span.start > now {
                let (total, overflow) = futureMinutes.addingReportingOverflow(part.minutes)
                guard !overflow else {
                    throw PlanPolicy.invalid
                }
                futureMinutes = total
            }
        }

        let spentMinutes = actualSeconds / PlanWorkPolicy.secondsPerMinute
        let remainingMinutes = item.estimatedMinutes.map { estimated in
            estimated <= spentMinutes ? .zero : estimated - spentMinutes
        }
        let gapMinutes = remainingMinutes.map { remaining in
            futureMinutes >= remaining ? .zero : remaining - futureMinutes
        }

        self.futureMinutes = futureMinutes
        self.actualSeconds = actualSeconds
        self.remainingMinutes = remainingMinutes
        self.gapMinutes = gapMinutes
        self.active = active
        self.firstBoundary = boundary
    }
}
