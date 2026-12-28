import Foundation
import Testing
@testable import PaperIsle

@Suite("复盘历史样本选择与估时建议")
struct WeekForecastTests {
    private enum Fixture {
        static let week = "2026-12-28"
        static let minute = PlanWorkPolicy.secondsPerMinute
        static let over = 32 * minute
        static let under = 28 * minute
        static let estimate = 30
        static let one = 1, two = 2, three = 3, four = 4, limit = 8
        static let remainder = 1
    }
    private let start: Date
    init() throws { start = try WeekPolicy.decode(Fixture.week) }

    private func rows(_ seconds: [Int]) -> [WeekForecast.Observation] {
        seconds.enumerated().map {
            .init(id: UUID(), completed: start.addingTimeInterval(-Double($0.offset + Fixture.one)),
                  estimate: Fixture.estimate, seconds: $0.element)
        }
    }

    @Test("偶数样本取中间两项均值，最后向上进位一次，极端值不拉高建议")
    func median() throws {
        let inputs = rows([Fixture.under, Fixture.over, Fixture.over + Fixture.remainder, PlanWorkPolicy.maxSeconds])
        let result = try #require(try WeekForecast.analyze(inputs, before: start))
        #expect(result.overCount == Fixture.three && result.underCount == Fixture.one)
        #expect(result.medianMinutes == Fixture.over / Fixture.minute + Fixture.one)
        #expect(result.suggestedMinutes == result.medianMinutes)
    }

    @Test("只看截止前最近八个有效样本，少用时间不自动下调，缺记录不补零")
    func cutoff() throws {
        var records = rows([Fixture.over, Fixture.over])
        records.append(.init(id: UUID(), completed: start, estimate: Fixture.estimate, seconds: Fixture.over))
        records.append(.init(id: UUID(), completed: start.addingTimeInterval(-Double(Fixture.one)), estimate: nil, seconds: Fixture.over))
        records.append(contentsOf: rows([.zero]))
        #expect(try WeekForecast.analyze(records, before: start) == nil)
        let values = rows(Array(repeating: Fixture.under, count: Fixture.limit) + [Fixture.over])
        let result = try #require(try WeekForecast.analyze(values.reversed(), before: start))
        #expect(result.sampleCount == Fixture.limit && result.underCount == Fixture.limit)
        #expect(result.suggestedMinutes == nil)
        let mixed = rows([Fixture.over, Fixture.over, Fixture.under, Fixture.under])
        let flat = try #require(try WeekForecast.analyze(mixed, before: start))
        #expect(flat.overCount == Fixture.two && flat.underCount == Fixture.two && flat.suggestedMinutes == nil)
        let extreme = rows(Array(repeating: PlanWorkPolicy.maxSeconds, count: Fixture.three))
        #expect(try WeekForecast.analyze(extreme, before: start)?.suggestedMinutes == nil)
    }

    @Test("重复执行、无效日期和越界值在筛选前拒绝")
    func invalid() throws {
        let inputs = rows([Fixture.over])
        #expect(throws: (any Error).self) { try WeekForecast.analyze(inputs + inputs, before: start) }
        #expect(throws: (any Error).self) { try WeekForecast.analyze(rows([Int.max]), before: start) }
        #expect(throws: (any Error).self) {
            try WeekForecast.analyze([.init(id: UUID(), completed: start, estimate: Int.max, seconds: .zero)], before: start)
        }
        #expect(throws: (any Error).self) {
            try WeekForecast.analyze(inputs, before: Date(timeIntervalSince1970: .nan))
        }
    }
}
