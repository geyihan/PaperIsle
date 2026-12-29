import Foundation

extension PlanExecution {
    /// Usually all entries are in the past. After a clock rollback, schedule
    /// the refresh for the first actual second or dated progress summary.
    /// Undated historical totals still establish that work has begun.
    static func firstEvidence(in item: PlanItem) -> Date? {
        var first: Date?
        if let entries = item.progressLog?.entries, entries.count <= PlanProgressPolicy.entryLimit {
            first = entries.first { !$0.summary.isEmpty && (try? PlanPolicy.validateDate($0.date)) != nil }?.date
        }
        guard item.actualSeconds > .zero else { return first }
        guard let log = item.workLog, log.undatedSeconds == .zero else { return PlanPolicy.earliest }
        for session in log.sessions {
            var needed = PlanWorkPolicy.millisecondsPerSecond
            for span in session.spans {
                let length = span.milliseconds
                if length >= needed {
                    let instant = span.start.addingTimeInterval(
                        TimeInterval(needed) / TimeInterval(PlanWorkPolicy.millisecondsPerSecond))
                    let boundary = min(instant, span.end)
                    first = min(first ?? boundary, boundary)
                    break
                }
                needed -= length
            }
        }
        return first
    }
}

extension PlanExecution.Phase {
    var hasReservationLabel: Bool {
        self == .upcoming || self == .current || self == .missed
    }

    func inReservation(_ interval: DateInterval, now: Date) -> Self {
        guard hasReservationLabel else { return self }
        guard interval.start < interval.end, (try? PlanPolicy.validateDate(interval.start)) != nil,
              (try? PlanPolicy.validateDate(interval.end)) != nil,
              (try? PlanPolicy.validateDate(now)) != nil else { return .unscheduled }
        if now < interval.start { return .upcoming }
        return now < interval.end ? .current : .missed
    }

    /// A task has one execution but can occupy more than one day in a week.
    /// A previous unconfirmed slot must not mark a future card as missed.
    func onReservationDay(_ day: Date, item: PlanItem, now: Date) -> Self {
        guard hasReservationLabel, let parts = item.scheduleParts else { return self }
        guard (try? PlanPolicy.validateDate(day)) != nil, (try? PlanPolicy.validateDate(now)) != nil,
              parts.count <= PlanSchedulePart.maximumCount else { return .unscheduled }
        let calendar = PlanPolicy.calendar
        switch calendar.compare(day, to: now, toGranularity: .day) {
        case .orderedAscending: return .missed
        case .orderedDescending: return .upcoming
        case .orderedSame:
            guard self == .missed else { return self }
            guard let first = parts.first(where: { calendar.isDate($0.day, inSameDayAs: day) }),
                  first.uses(calendar.timeZone), let range = try? first.interval() else { return .unscheduled }
            return inReservation(range, now: now)
        }
    }
}
