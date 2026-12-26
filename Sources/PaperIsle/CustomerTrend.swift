import Foundation
import IsleCore

private enum CustomerTrendConfig {
    static let monthWindow = 36
    static let quarterWindow = 12
    static let monthsPerYear = 12
    static let monthBase = 1
    static let missing = "未找到可核对的计划或完成记录，环比与同比不可比"
    static func summary(_ actual: Int, _ projects: Int, _ previous: String, _ lastYear: String) -> String {
        "完成 \(actual) 项，涉及 \(projects) 个项目，环比 \(previous)，同比 \(lastYear)"
    }
}

struct CustomerTrend: Identifiable, Sendable {
    let id: String
    let label: String
    let rows: [ReportFacts]
    let summary: String

    static func build(
        period: ReportPeriod,
        items: [PlanItem],
        parents: Set<UUID>,
        labels: [String: String],
        owners: [String: String]
    ) throws -> [CustomerTrend] {
        try Task.checkCancellation()
        guard period.unit != .week,
              items.count <= PlanPolicy.maxItems,
              parents.count <= PlanPolicy.maxItems,
              labels.count <= PlanPolicy.maxPreferences
        else { throw PlanPolicy.invalid }

        let periods = try buildPeriods(endingAt: period)
        let calendar = period.calendar
        let step = period.unit.step
        var indexBySlot = [Int: Int](minimumCapacity: periods.count)
        for (index, rowPeriod) in periods.enumerated() {
            indexBySlot[slot(for: rowPeriod.start, calendar: calendar, step: step)] = index
        }

        let orderedCustomers = labels.sorted {
            $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key
        }
        let customerIndex = Dictionary(uniqueKeysWithValues: orderedCustomers.enumerated().map { ($1.key, $0) })
        var buckets = Array(repeating: Array(repeating: [PlanItem](), count: periods.count), count: orderedCustomers.count)

        for item in items {
            try Task.checkCancellation()
            guard let projectID = item.project?.id,
                  let customerID = owners[projectID],
                  let ownerIndex = customerIndex[customerID]
            else { throw PlanPolicy.invalid }

            let completedIndex = item.completed.flatMap { indexBySlot[slot(for: $0, calendar: calendar, step: step)] }
            let plannedIndex = item.planned.flatMap { indexBySlot[slot(for: $0, calendar: calendar, step: step)] }
            if let completedIndex { buckets[ownerIndex][completedIndex].append(item) }
            if let plannedIndex, plannedIndex != completedIndex { buckets[ownerIndex][plannedIndex].append(item) }
        }

        let previousPeriod = try period.comparison(yearOverYear: false)
        let lastYearPeriod = try period.comparison(yearOverYear: true)
        let previousIndex = previousPeriod.flatMap { indexBySlot[slot(for: $0.start, calendar: calendar, step: step)] }
        let lastYearIndex = lastYearPeriod.flatMap { indexBySlot[slot(for: $0.start, calendar: calendar, step: step)] }

        return try orderedCustomers.enumerated().map { ownerIndex, entry in
            try Task.checkCancellation()
            let rows = try periods.enumerated().map { index, rowPeriod -> ReportFacts in
                try Task.checkCancellation()
                return try ReportFacts(period: rowPeriod, items: buckets[ownerIndex][index], parents: parents)
            }
            guard let current = rows.last else { throw PlanPolicy.invalid }

            let actual = current.completed.count
            let projectCount = Set(current.completed.compactMap { $0.project?.id }).count
            let previousCount = priorCompletedCount(rows: rows, prior: previousPeriod, index: previousIndex)
            let lastYearCount = priorCompletedCount(rows: rows, prior: lastYearPeriod, index: lastYearIndex)
            let mom = ReportPeriod.change(current: actual, previous: previousCount)
            let yoy = ReportPeriod.change(current: actual, previous: lastYearCount)
            let date = PlanReport.Format.date(period.start, month: true)
            let progress = period.now < period.end ? PeriodUI.current + PlanReport.Format.separator : ""
            let scope = period.unit == .quarter ? PeriodUI.quarter : PeriodUI.month
            let value = current.observed
                ? CustomerTrendConfig.summary(actual, projectCount, mom, yoy) : CustomerTrendConfig.missing
            let summary = scope + PlanReport.Format.separator + date + PlanReport.Format.separator + progress + value
            return CustomerTrend(id: entry.key, label: entry.value, rows: rows, summary: summary)
        }
    }

    private static func buildPeriods(endingAt period: ReportPeriod) throws -> [ReportPeriod] {
        let count = period.unit == .quarter ? CustomerTrendConfig.quarterWindow : CustomerTrendConfig.monthWindow
        var periods = [ReportPeriod]()
        periods.reserveCapacity(count)

        for offset in (-(count - 1))...0 {
            try Task.checkCancellation()
            if offset == 0 {
                periods.append(period)
                continue
            }
            guard let shifted = period.calendar.date(
                byAdding: .month,
                value: offset * period.unit.step,
                to: period.start
            ) else { throw PlanPolicy.invalid }
            let rowStart = period.calendar.startOfDay(for: shifted)
            guard rowStart >= PlanPolicy.earliest else { continue }
            try periods.append(ReportPeriod(
                unit: period.unit,
                focus: rowStart,
                now: period.now,
                zone: period.calendar.timeZone
            ))
        }
        return periods
    }

    private static func slot(for date: Date, calendar: Calendar, step: Int) -> Int {
        let components = calendar.dateComponents([.year, .month], from: date)
        guard let year = components.year, let month = components.month else { return .min }
        return (year * CustomerTrendConfig.monthsPerYear + month - CustomerTrendConfig.monthBase) / step
    }

    private static func priorCompletedCount(rows: [ReportFacts], prior: ReportPeriod?, index: Int?) -> Int? {
        guard let prior, let index else { return nil }
        let row = rows[index]
        let actual = row.completed.lazy.filter { ($0.completed ?? .distantFuture) <= prior.now }.count
        return actual > .zero || (row.firstScheduled ?? .distantFuture) <= prior.now ? actual : nil
    }
}
