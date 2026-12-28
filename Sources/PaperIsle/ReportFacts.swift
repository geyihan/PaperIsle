import Foundation
import IsleCore

/// A calendar and instant are frozen together for the lifetime of a report.
struct ReportPeriod: Equatable, Sendable {
    enum Unit: String, Codable, CaseIterable, Sendable {
        case week, month, quarter
        static let quarterMonths = 3
        var component: Calendar.Component { self == .week ? .weekOfYear : .month }
        var step: Int { self == .quarter ? Self.quarterMonths : 1 }
    }
    let unit: Unit
    let start, end, nextEnd, now: Date
    let calendar: Calendar

    init(unit: Unit, focus: Date, now: Date, zone: TimeZone = .current) throws {
        try PlanPolicy.validateDate(focus)
        try PlanPolicy.validateDate(now)
        var cal = PlanPolicy.calendar
        cal.timeZone = zone
        guard let interval = cal.dateInterval(of: unit.component, for: focus) else { throw PlanPolicy.invalid }
        let offset = unit == .quarter ? (cal.component(.month, from: focus) - 1) % unit.step : 0
        guard let first = cal.date(byAdding: .month, value: -offset, to: interval.start),
              let second = cal.date(byAdding: unit.component, value: unit.step, to: first),
              let third = cal.date(byAdding: unit.component, value: unit.step, to: second)
        else { throw PlanPolicy.invalid }
        start = cal.startOfDay(for: first)
        end = cal.startOfDay(for: second)
        nextEnd = cal.startOfDay(for: third)
        guard start <= now, start <= focus, focus < end, end < nextEnd else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(start)
        self.unit = unit
        self.now = now
        calendar = cal
    }

    func contains(_ date: Date?) -> Bool {
        guard let date else { return false }
        return date >= start && date < end
    }
}

/// The caller resolves access and customer ownership before aggregation.
/// Keep the weekly outcome count and the project leaf count distinct.
struct ReportFacts: Sendable {
    let period: ReportPeriod
    private(set) var completed = [PlanItem](), upcoming = [PlanItem](), overdue = [PlanItem]()
    private(set) var planned = 0, finished = 0, carried = 0, unscheduled = 0, extra = 0
    private(set) var leaf = 0, actualSeconds = 0, recorded = 0, late = 0
    var minutes: Int { actualSeconds / PlanWorkPolicy.secondsPerMinute }
    private(set) var firstScheduled: Date?
    var observed: Bool { !completed.isEmpty || (firstScheduled ?? .distantFuture) <= period.now }
    var rate: String { PlanStats.rate(finished: finished, total: planned) }

    init(period: ReportPeriod, items: [PlanItem], parents: Set<UUID> = []) throws {
        guard items.count <= PlanPolicy.maxItems, parents.count <= PlanPolicy.maxItems else { throw PlanPolicy.invalid }
        self.period = period
        var seen = Set<UUID>()
        try Task.checkCancellation()
        for item in items where !item.missing && item.status.countsAsWork {
            try Task.checkCancellation()
            guard seen.insert(item.reviewIdentity).inserted else { throw PlanArchivePolicy.invalidSync }
            let scheduled = period.contains(item.planned)
            if scheduled, let date = item.planned {
                firstScheduled = min(date, firstScheduled ?? date)
                if !item.extra { planned += 1 }
            }
            guard item.status == .done else {
                if let due = item.due, due < min(period.now, period.end) { overdue.append(item) }
                if let date = item.planned, date >= period.end, date < period.nextEnd { upcoming.append(item) }
                continue
            }
            guard let at = item.completed, period.contains(at), at <= period.now else { continue }
            completed.append(item)
            if scheduled && !item.extra { finished += 1 }
            if item.extra { extra += 1 }
            if item.planned == nil { unscheduled += 1 }
            else if !scheduled { carried += 1 }
            if !parents.contains(item.id) { leaf += 1 }
            if let due = item.due, at > due { late += 1 }
        }
        // Completed work uses lifetime effort. Validate the ledger across tasks
        // and round only the final total for callers that still need minutes.
        try PlanWorkLog.validate(completed)
        for item in completed {
            let seconds = item.actualSeconds
            if seconds > .zero {
                actualSeconds += seconds
                recorded += 1
            }
        }
        try completed.sort {
            try Task.checkCancellation()
            return ($0.completed ?? .distantPast) > ($1.completed ?? .distantPast)
        }
    }
}
