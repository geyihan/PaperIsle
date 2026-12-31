import Foundation
import Testing
@testable import PaperIsle

@Suite("四象限临时周期导航")
struct QuadrantPeriodBarTests {
    private typealias Cursor = QuadrantPeriodCursor
    private enum Fixture {
        static let december = DateComponents(year: 2026, month: 12, day: 31)
        static let january = DateComponents(year: 2027, month: 1, day: 1)
        static let previous = -1, next = 1
    }

    private let today: Date
    private let newYear: Date

    init() throws {
        today = try #require(PlanPolicy.calendar.date(from: Fixture.december))
        newYear = try #require(PlanPolicy.calendar.date(from: Fixture.january))
    }

    @Test("默认日期跟随今天，跨年周前后翻页后仍回到当前周")
    func relativePeriods() throws {
        let start = Cursor(period: nil, horizon: .today, today: today)
        let following = try #require(start.shifted(Fixture.next))
        #expect(following.current?.focus == newYear)
        #expect(following.reset == start)
        let week = try #require(start.selecting(.week))
        #expect(week.period == nil && week.horizon == .currentWeek)
        #expect(week.current?.contains(newYear) == true)
        #expect(week.current?.title == TaskBoardPeriod(unit: .week, focus: today).title)
        let next = try #require(week.shifted(Fixture.next))
        #expect(next.current?.contains(newYear) == false)
        #expect(next.shifted(Fixture.previous) == week)
        #expect(next.reset == week)
    }

    @Test("按月使用临时日期并丢弃看板子筛选，切换范围清除日期")
    func monthAndHorizons() throws {
        let origin = TaskBoardPeriod(unit: .day, focus: newYear, subset: .done)
        let cursor = Cursor(period: origin, horizon: .noDate, today: today)
        #expect(cursor.choice == .day && cursor.current?.subset == .period)
        let january = try #require(cursor.selecting(.month))
        #expect(january.period == TaskBoardPeriod(unit: .month, focus: newYear))
        #expect(!january.usesSavedHorizon)
        let december = try #require(january.shifted(Fixture.previous))
        #expect(december.current?.contains(today) == true)
        #expect(december.current?.contains(newYear) == false)
        #expect(january.reset?.period == TaskBoardPeriod(unit: .month, focus: today))
        for option: Cursor.Choice in [.all, .undated, .upcoming] {
            let next = try #require(january.selecting(option))
            #expect(next.choice == option && next.period == nil && next.current == nil)
            #expect(next.usesSavedHorizon)
            #expect(next.shifted(Fixture.previous) == nil)
            #expect(next.reset?.horizon == .today)
        }
    }

    @Test("日期越界不能继续翻页，今天可恢复错误日期")
    func bounds() {
        let lower = Cursor(period: nil, horizon: .today, today: PlanPolicy.earliest)
        let upper = Cursor(period: nil, horizon: .today, today: PlanPolicy.latest)
        #expect(lower.shifted(Fixture.previous) == nil)
        #expect(upper.shifted(Fixture.next) == nil)
        let invalid = Cursor(period: .init(focus: .distantFuture), horizon: .allActive, today: today)
        #expect(invalid.selecting(.week) == nil)
        #expect(invalid.reset?.current?.focus == today)
    }
}
