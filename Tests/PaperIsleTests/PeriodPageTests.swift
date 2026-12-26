import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("PeriodPage")
struct PeriodPageTests {
    private enum Config {
        static let shanghaiID = "Asia/Shanghai"
        static let invalidZoneID = "Invalid/Nowhere"
        static let sampleFolders: Set<String> = ["folder-a", "folder-b"]
    }

    private static func makeZone(_ identifier: String = Config.shanghaiID) throws -> TimeZone {
        try #require(TimeZone(identifier: identifier))
    }

    private static func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        hour: Int = 0,
        minute: Int = 0,
        zone: TimeZone
    ) throws -> Date {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let components = DateComponents(
            timeZone: zone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        )
        return try #require(calendar.date(from: components))
    }

    @Test("Validates month and quarter contexts and rejects invalid dates or zones")
    func contextValidation() throws {
        let zone = try Self.makeZone()
        let monthStart = try Self.makeDate(2026, 2, 1, zone: zone)
        let midMonth = try Self.makeDate(2026, 2, 10, zone: zone)
        let quarterStart = try Self.makeDate(2026, 1, 1, zone: zone)
        let nonQuarterStart = try Self.makeDate(2026, 2, 1, zone: zone)

        let validMonth = ReportContext(
            kind: .month,
            date: monthStart,
            filter: .init(),
            folders: Config.sampleFolders,
            zone: zone.identifier
        )
        try validMonth.validate()
        #expect(validMonth.kind.periodUnit == .month)

        let validQuarter = ReportContext(
            kind: .quarter,
            date: quarterStart,
            filter: .init(),
            folders: nil,
            zone: zone.identifier
        )
        try validQuarter.validate()
        #expect(validQuarter.kind.periodUnit == .quarter)

        let invalidMonthStart = ReportContext(
            kind: .month,
            date: midMonth,
            filter: .init(),
            folders: nil,
            zone: zone.identifier
        )
        #expect(throws: (any Error).self) { try invalidMonthStart.validate() }

        let invalidQuarterStart = ReportContext(
            kind: .quarter,
            date: nonQuarterStart,
            filter: .init(),
            folders: nil,
            zone: zone.identifier
        )
        #expect(throws: (any Error).self) { try invalidQuarterStart.validate() }

        let invalidZone = ReportContext(
            kind: .month,
            date: monthStart,
            filter: .init(),
            folders: nil,
            zone: Config.invalidZoneID
        )
        #expect(throws: (any Error).self) { try invalidZone.validate() }

        let dayWithFolders = ReportContext(
            kind: .day,
            date: monthStart,
            filter: .init(),
            folders: Config.sampleFolders,
            zone: zone.identifier
        )
        #expect(throws: (any Error).self) { try dayWithFolders.validate() }
    }

    @Test("Computes month and quarter period bounds and excludes future starts")
    func periodBoundaries() throws {
        let zone = try Self.makeZone()
        let janStart = try Self.makeDate(2026, 1, 1, zone: zone)
        let febStart = try Self.makeDate(2026, 2, 1, zone: zone)
        let marStart = try Self.makeDate(2026, 3, 1, zone: zone)
        let aprStart = try Self.makeDate(2026, 4, 1, zone: zone)
        let julStart = try Self.makeDate(2026, 7, 1, zone: zone)
        let midFeb = try Self.makeDate(2026, 2, 15, hour: 12, zone: zone)

        let quarter = try ReportPeriod(unit: .quarter, focus: janStart, now: midFeb, zone: zone)
        #expect(quarter.start == janStart)
        #expect(quarter.end == aprStart)
        #expect(quarter.nextEnd == julStart)
        #expect(quarter.contains(janStart))
        #expect(quarter.contains(febStart))
        #expect(!quarter.contains(aprStart))

        let startedMonths = try (0..<ReportPeriod.Unit.quarterMonths).compactMap { offset -> ReportPeriod? in
            let date = try #require(quarter.calendar.date(byAdding: .month, value: offset, to: quarter.start))
            let start = quarter.calendar.startOfDay(for: date)
            guard start <= midFeb else { return nil }
            return try ReportPeriod(unit: .month, focus: start, now: midFeb, zone: zone)
        }
        #expect(startedMonths.count == 2)
        #expect(startedMonths[0].start == janStart)
        #expect(startedMonths[1].start == febStart)
        #expect(throws: (any Error).self) {
            try ReportPeriod(unit: .month, focus: marStart, now: midFeb, zone: zone)
        }
    }

    @Test("Builds empty ReportFacts baseline for month and quarter periods")
    func emptyFactsBaseline() throws {
        let zone = try Self.makeZone()
        let janStart = try Self.makeDate(2026, 1, 1, zone: zone)
        let now = try Self.makeDate(2026, 2, 15, zone: zone)

        let monthPeriod = try ReportPeriod(unit: .month, focus: janStart, now: now, zone: zone)
        let monthFacts = try ReportFacts(period: monthPeriod, items: [], parents: [])
        #expect(monthFacts.planned == 0)
        #expect(monthFacts.finished == 0)
        #expect(monthFacts.carried == 0)
        #expect(monthFacts.unscheduled == 0)
        #expect(monthFacts.leaf == 0)
        #expect(monthFacts.minutes == 0)
        #expect(monthFacts.recorded == 0)
        #expect(monthFacts.late == 0)
        #expect(monthFacts.completed.isEmpty)
        #expect(monthFacts.upcoming.isEmpty)
        #expect(monthFacts.overdue.isEmpty)
    }
}
