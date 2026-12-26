import Foundation
import Testing
@testable import PaperIsle

@Suite("确定性自然语言日期、时刻与时长解析")
struct NaturalDateParserTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date // 2026-12-28 (Monday)

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("相对日期、星期、月日、时刻与时长精确解析并清理标题")
    func deterministicPatterns() throws {
        let m1 = try #require(NaturalDateParser.parse("明天 下午3点半 核对合同 1.5h", referenceDate: monday, calendar: calendar))
        #expect(!m1.ambiguous)
        #expect(m1.plannedDay == (try day(1)))
        #expect(m1.plannedClock == PlanClock(hour: 15, minute: 30))
        #expect(m1.estimatedMinutes == 90)
        #expect(m1.cleanedTitle == "核对合同")

        let m2 = try #require(NaturalDateParser.parse("下周一 10:00 周会 45分钟", referenceDate: monday, calendar: calendar))
        #expect(m2.plannedDay == (try day(7)))
        #expect(m2.plannedClock == PlanClock(hour: 10, minute: 0))
        #expect(m2.estimatedMinutes == 45)
        #expect(m2.cleanedTitle == "周会")

        let m3 = try #require(NaturalDateParser.parse("交付物 +3d 30m", referenceDate: monday, calendar: calendar))
        #expect(m3.plannedDay == (try day(3)) && m3.estimatedMinutes == 30 && m3.cleanedTitle == "交付物")

        let m4 = try #require(NaturalDateParser.parse("2027年1月5日 晚上8点 上线评审 2小时", referenceDate: monday, calendar: calendar))
        #expect(m4.plannedDay == (try day(8)))
        #expect(m4.plannedClock == PlanClock(hour: 20, minute: 0))
        #expect(m4.estimatedMinutes == 120)
        #expect(m4.cleanedTitle == "上线评审")

        let m5 = try #require(NaturalDateParser.parse("12/30 客户演示", referenceDate: monday, calendar: calendar))
        #expect(m5.plannedDay == (try day(2)) && m5.cleanedTitle == "客户演示")
    }

    @Test("多处日期歧义绝不猜测吞字，版本号与普通文字不误触发")
    func ambiguityAndNonDates() {
        let ambiguous = NaturalDateParser.parse("明天或后天核对交付", referenceDate: monday, calendar: calendar)
        #expect(ambiguous?.ambiguous == true)
        #expect(ambiguous?.hasStructuredFields == false)
        #expect(ambiguous?.plannedDay == nil)
        #expect(ambiguous?.cleanedTitle == "明天或后天核对交付")

        #expect(NaturalDateParser.parse("发布 纸屿 0.61.0 正式版", referenceDate: monday, calendar: calendar) == nil)
        #expect(NaturalDateParser.parse(String(repeating: "甲", count: PlanPolicy.maxTitle + 1), referenceDate: monday) == nil)
    }

    @Test("时长解析溢出保护、范围边界、负数规避与小数小时")
    func durationOverflowAndBoundaries() throws {
        let range = PlanCapacitySettings.estimatedRange
        let twentyDigitMinutes = String(repeating: "9", count: 20) + "m"
        let fourHundredDigitHours = String(repeating: "9", count: 400) + "h"

        #expect(NaturalDateParser.parse("任务 \(twentyDigitMinutes)", referenceDate: monday, calendar: calendar) == nil)
        #expect(NaturalDateParser.parse(fourHundredDigitHours, referenceDate: monday, calendar: calendar) == nil)
        #expect(NaturalDateParser.parse("任务 \(range.lowerBound - 1)m", referenceDate: monday, calendar: calendar) == nil)
        #expect(NaturalDateParser.parse("任务 \(range.upperBound + 1)m", referenceDate: monday, calendar: calendar) == nil)
        #expect(NaturalDateParser.parse("任务 -30m", referenceDate: monday, calendar: calendar) == nil)

        let lowerMatch = try #require(NaturalDateParser.parse("任务 \(range.lowerBound)m", referenceDate: monday, calendar: calendar))
        #expect(lowerMatch.estimatedMinutes == range.lowerBound)
        #expect(lowerMatch.cleanedTitle == "任务")

        let upperMatch = try #require(NaturalDateParser.parse("任务 \(range.upperBound)m", referenceDate: monday, calendar: calendar))
        #expect(upperMatch.estimatedMinutes == range.upperBound)
        #expect(upperMatch.cleanedTitle == "任务")

        let overflowWithDate = try #require(NaturalDateParser.parse("明天 \(twentyDigitMinutes) 评审", referenceDate: monday, calendar: calendar))
        #expect(overflowWithDate.plannedDay == (try day(1)))
        #expect(overflowWithDate.estimatedMinutes == nil)
        #expect(overflowWithDate.cleanedTitle == "\(twentyDigitMinutes) 评审")

        let outOfRangeWithDate = try #require(NaturalDateParser.parse("明天 \(range.upperBound + 1)m 评审", referenceDate: monday, calendar: calendar))
        #expect(outOfRangeWithDate.plannedDay == (try day(1)))
        #expect(outOfRangeWithDate.estimatedMinutes == nil)
        #expect(outOfRangeWithDate.cleanedTitle == "\(range.upperBound + 1)m 评审")

        let negativeWithDate = try #require(NaturalDateParser.parse("明天 -30m 评审", referenceDate: monday, calendar: calendar))
        #expect(negativeWithDate.plannedDay == (try day(1)))
        #expect(negativeWithDate.estimatedMinutes == nil)
        #expect(negativeWithDate.cleanedTitle == "-30m 评审")

        let fractionalHours = try #require(NaturalDateParser.parse("明天 1.25h 评审", referenceDate: monday, calendar: calendar))
        #expect(fractionalHours.plannedDay == (try day(1)))
        #expect(fractionalHours.estimatedMinutes == 75)
        #expect(fractionalHours.cleanedTitle == "评审")

        let fractionalChineseHours = try #require(NaturalDateParser.parse("评审 0.75小时", referenceDate: monday, calendar: calendar))
        #expect(fractionalChineseHours.estimatedMinutes == 45)
        #expect(fractionalChineseHours.cleanedTitle == "评审")

        let roundedFractionalHours = try #require(NaturalDateParser.parse("评审 1.01h", referenceDate: monday, calendar: calendar))
        #expect(roundedFractionalHours.estimatedMinutes == 61)
        #expect(roundedFractionalHours.cleanedTitle == "评审")
    }
}
