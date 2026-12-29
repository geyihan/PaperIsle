import Foundation
import IsleCore

/// The task holds the only work log. Its first scheduled day is a mirror,
/// not an additional segment. At the start instant a block is already active.
struct PlanRemainder: Equatable, Sendable {
    let estimateMinutes: Int?
    let futureMinutes: Int
    let actualSeconds: Int
    let remainingMinutes: Int?
    let gapMinutes: Int?
    let active: Bool
    let firstBoundary: Date?
    private let segmented: Bool

    init(item: PlanItem, now: Date, calendar: Calendar = PlanPolicy.calendar,
         catalog: OmniCatalog? = nil, settings: PlanCapacitySettings = .init()) throws {
        try PlanPolicy.validateDate(now)
        try item.validate()

        let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
        if let estimate, !PlanCapacitySettings.estimatedRange.contains(estimate) { throw PlanPolicy.invalid }
        let actualSeconds = item.actualSeconds
        guard actualSeconds >= .zero else {
            throw PlanPolicy.invalid
        }

        var futureMinutes = Int.zero
        var active = false
        var previousEnd: Date?

        var boundary: Date?
        // A timed, unsplit task reserves its own block. A date-only task has
        // no timed booking to subtract and may still be assigned a clock.
        if item.scheduleParts == nil, item.planned != nil {
            try settings.validate()
            if let span = try MeetingSchedule.interval(for: item, catalog: catalog, settings: settings, calendar: calendar) {
                if span.start > now {
                    futureMinutes = max(estimate ?? settings.defaultBlockMinutes, DayTimelineLayout.minBlockMinutes)
                    boundary = span.start
                } else if span.end > now {
                    active = true
                    boundary = span.end
                }
            }
        }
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
        let remainingMinutes = estimate.map { estimated in
            estimated <= spentMinutes ? .zero : estimated - spentMinutes
        }
        let gapMinutes = remainingMinutes.map { remaining in
            futureMinutes >= remaining ? .zero : remaining - futureMinutes
        }

        self.segmented = item.scheduleParts != nil
        self.estimateMinutes = estimate
        self.futureMinutes = futureMinutes
        self.actualSeconds = actualSeconds
        self.remainingMinutes = remainingMinutes
        self.gapMinutes = gapMinutes
        self.active = active
        self.firstBoundary = boundary
    }

    /// A placement represents only the new minutes. The scheduler accepts
    /// remaining work including any reservations that will be kept.
    func confirmedRemaining(forReservation minutes: Int) throws -> Int {
        guard segmented, !active, let gapMinutes, let remainingMinutes,
              PlanCapacitySettings.estimatedRange.contains(minutes), minutes <= gapMinutes else {
            throw PlanPolicy.invalid
        }
        let (total, overflow) = futureMinutes.addingReportingOverflow(minutes)
        guard !overflow, PlanCapacitySettings.estimatedRange.contains(total),
              total <= remainingMinutes else { throw PlanPolicy.invalid }
        return total
    }
}
