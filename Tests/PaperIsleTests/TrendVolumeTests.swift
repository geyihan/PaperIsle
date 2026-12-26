import Foundation
import Testing
@testable import PaperIsle

private enum TrendVolumeConfig {
    static let year = 2024, month = 4, day = 1, noonHour = 12
    static let monthWindow = 36, quarterWindow = 12
    static let path = ["合成"]
    static let projectPrefix = "p-", customerPrefix = "c-", labelPrefix = "客户-"
    static let remotePrefix = "of-", itemPrefix = "任务-"
}

struct TrendVolumeTests {
    @Test func buildHandlesMaxVolumeAcrossMonthAndQuarter() throws {
        let day = try Self.safeLocalDay()
        let count = PlanPolicy.maxPreferences
        let keys = (0..<count).map { "\(TrendVolumeConfig.projectPrefix)\($0)" }
        let labels = Dictionary(uniqueKeysWithValues: (0..<count).map {
            ("\(TrendVolumeConfig.customerPrefix)\($0)", "\(TrendVolumeConfig.labelPrefix)\($0)")
        })
        let owners = Dictionary(uniqueKeysWithValues: (0..<count).map {
            (keys[$0], "\(TrendVolumeConfig.customerPrefix)\($0)")
        })
        var items: [PlanItem] = []
        items.reserveCapacity(PlanPolicy.maxItems)
        for i in 0..<PlanPolicy.maxItems {
            let isRemote = i < PlanPolicy.maxRemote
            items.append(PlanItem(
                title: "\(TrendVolumeConfig.itemPrefix)\(i)",
                origin: isRemote ? .omniFocus : .local,
                status: .done,
                planned: day,
                completed: day,
                project: PlanFacet(id: keys[i % count], path: TrendVolumeConfig.path),
                remoteID: isRemote ? "\(TrendVolumeConfig.remotePrefix)\(i)" : nil
            ))
        }
        let monthPeriod = try ReportPeriod(unit: .month, focus: day, now: day)
        let quarterPeriod = try ReportPeriod(unit: .quarter, focus: day, now: day)
        let monthTrends = try CustomerTrend.build(
            period: monthPeriod, items: items, parents: [], labels: labels, owners: owners
        )
        let quarterTrends = try CustomerTrend.build(
            period: quarterPeriod, items: items, parents: [], labels: labels, owners: owners
        )
        let expected = [
            (monthTrends, TrendVolumeConfig.monthWindow),
            (quarterTrends, TrendVolumeConfig.quarterWindow)
        ]
        #expect(expected.allSatisfy { trends, window in
            trends.count == count
                && trends.allSatisfy { $0.rows.count == window }
                && Self.totalCompleted(in: trends) == PlanPolicy.maxItems
        })
    }

    @Test func buildRejectsMoreThanMaxPreferenceLabels() throws {
        let day = try Self.safeLocalDay()
        let period = try ReportPeriod(unit: .month, focus: day, now: day)
        let labels = Dictionary(uniqueKeysWithValues: (0...PlanPolicy.maxPreferences).map {
            ("\(TrendVolumeConfig.customerPrefix)\($0)", "\(TrendVolumeConfig.labelPrefix)\($0)")
        })
        #expect(throws: (any Error).self) {
            _ = try CustomerTrend.build(period: period, items: [], parents: [], labels: labels, owners: [:])
        }
    }

    private static func safeLocalDay() throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = calendar.date(from: DateComponents(
            year: TrendVolumeConfig.year,
            month: TrendVolumeConfig.month,
            day: TrendVolumeConfig.day,
            hour: TrendVolumeConfig.noonHour
        ))
        return try #require(date)
    }

    private static func totalCompleted(in trends: [CustomerTrend]) -> Int {
        trends.reduce(0) { sum, trend in sum + trend.rows.reduce(0) { $0 + $1.completed.count } }
    }
}
