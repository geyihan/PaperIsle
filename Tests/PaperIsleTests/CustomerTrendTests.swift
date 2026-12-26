import Foundation
import Testing
@testable import PaperIsle

private enum Fixture {
    static let zone = TimeZone(secondsFromGMT: 0) ?? .current
    static let title = "test"
    static let project = PlanFacet(id: "p", path: ["合成"])
    static let labels = ["a": "甲"], owners = ["p": "a"]
    static let incomparable = "不可比", noBase = "无基数"
    static let monthRows = 36, quarterRows = 12

    static func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) throws -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return try #require(cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }

    static func done(planned: Date?, completed: Date) -> PlanItem {
        PlanItem(title: title, status: .done, planned: planned, completed: completed, project: project)
    }
}

@Suite("CustomerTrendTests")
struct CustomerTrendTests {
    @Test func periodComparisonLeapDayAndClosedMonth() throws {
        let feb29 = try Fixture.date(2024, 2, 29), jan1 = try Fixture.date(2024, 1, 1, hour: 0)
        let jan29 = try Fixture.date(2024, 1, 29), mar5 = try Fixture.date(2024, 3, 5)
        let feb1Prev = try Fixture.date(2023, 2, 1, hour: 0), mar1Prev = try Fixture.date(2023, 3, 1, hour: 0)

        let partial = try ReportPeriod(unit: .month, focus: feb29, now: feb29, zone: Fixture.zone)
        let partialYoY = try partial.comparison(yearOverYear: true)
        #expect(partialYoY == nil)
        let partialMoM = try partial.comparison(yearOverYear: false)
        let prevMonth = try #require(partialMoM)
        #expect(prevMonth.start == jan1)
        #expect(prevMonth.calendar.isDate(prevMonth.now, inSameDayAs: jan29))

        let closed = try ReportPeriod(unit: .month, focus: feb29, now: mar5, zone: Fixture.zone)
        let closedYoY = try closed.comparison(yearOverYear: true)
        let priorYear = try #require(closedYoY)
        #expect(priorYear.start == feb1Prev && priorYear.end == mar1Prev && priorYear.now >= priorYear.end)
    }

    @Test func distinguishMissingFromZeroAndCompareOnlyElapsedTime() throws {
        let feb = try Fixture.date(2024, 2, 2)
        let march = try Fixture.date(2024, 3, 7)
        let april = try Fixture.date(2024, 4, 4)
        let period = try ReportPeriod(unit: .month, focus: april, now: april, zone: Fixture.zone)
        func trend(_ items: [PlanItem]) throws -> CustomerTrend {
            let list = try CustomerTrend.build(period: period, items: items, parents: [],
                                                labels: Fixture.labels, owners: Fixture.owners)
            return try #require(list.first)
        }
        let previous = Fixture.done(planned: nil, completed: march)
        let actual = Fixture.done(planned: nil, completed: april)
        let missing = try trend([previous])
        #expect(missing.rows.last?.observed == false)
        #expect(!missing.summary.contains("-100%"))
        let late = try trend([previous, actual])
        #expect(late.summary.contains("环比 不可比"))
        let planned = PlanItem(title: Fixture.title, planned: try Fixture.date(2024, 3, 2), project: Fixture.project)
        let zero = try trend([planned, previous, actual])
        #expect(zero.summary.contains("环比 无基数"))
        let early = Fixture.done(planned: feb, completed: try Fixture.date(2024, 3, 2))
        let same = try trend([previous, early, actual])
        #expect(same.summary.contains("环比 0%"))
    }

    @Test func periodChangeEdgeCases() {
        #expect(ReportPeriod.change(current: 5, previous: nil) == Fixture.incomparable)
        #expect(ReportPeriod.change(current: 5, previous: 0) == Fixture.noBase)
        let normal = ReportPeriod.change(current: 6, previous: 4)
        #expect(normal == "+50%")
    }

    @Test func buildMonthTrendCrossMonthAndUnscheduled() throws {
        let feb10 = try Fixture.date(2024, 2, 10), mar10 = try Fixture.date(2024, 3, 10)
        let mar20 = try Fixture.date(2024, 3, 20)
        let period = try ReportPeriod(unit: .month, focus: mar20, now: mar20, zone: Fixture.zone)
        let unscheduled = Fixture.done(planned: nil, completed: mar10)
        let crossMonth = Fixture.done(planned: feb10, completed: mar10)
        let trends = try CustomerTrend.build(
            period: period, items: [unscheduled, crossMonth], parents: [], labels: Fixture.labels, owners: Fixture.owners
        )
        #expect(trends.count == 1)
        let rows = try #require(trends.first?.rows)
        try #require(rows.count == Fixture.monthRows)
        #expect(zip(rows, rows.dropFirst()).allSatisfy { $0.period.start < $1.period.start })
        let prevRow = rows[rows.count - 2], currRow = rows[rows.count - 1]
        #expect(currRow.period.start == period.start && currRow.unscheduled == 1)
        #expect(prevRow.completed.isEmpty && currRow.completed.contains { $0.id == crossMonth.id })
        let crossCount = rows.reduce(0) { $0 + $1.completed.filter { $0.id == crossMonth.id }.count }
        #expect(crossCount == 1)
    }

    @Test func buildQuarterEmptyCustomerAndMissingOwner() throws {
        let mar20 = try Fixture.date(2024, 3, 20)
        let period = try ReportPeriod(unit: .quarter, focus: mar20, now: mar20, zone: Fixture.zone)
        let trends = try CustomerTrend.build(
            period: period, items: [], parents: [], labels: Fixture.labels, owners: Fixture.owners
        )
        #expect(trends.count == 1)
        let rows = try #require(trends.first?.rows)
        #expect(rows.count == Fixture.quarterRows)
        #expect(zip(rows, rows.dropFirst()).allSatisfy { $0.period.start < $1.period.start })
        #expect(rows.allSatisfy { $0.completed.isEmpty })
        let item = Fixture.done(planned: mar20, completed: mar20)
        #expect(throws: (any Error).self) {
            _ = try CustomerTrend.build(period: period, items: [item], parents: [], labels: Fixture.labels, owners: [:])
        }
    }
}
