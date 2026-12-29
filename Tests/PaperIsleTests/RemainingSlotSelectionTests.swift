import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("补排空档与精确拖放")
struct RemainingSlotSelectionTests {
    private enum Fixture {
        static let baseDay = "2026-12-28"
        static let minute = GanttSlotPlan.secondsPerMinute, halfMinute = minute / 2
        static let hour = PlanClock.minutesPerHour, half = PlanCapacitySettings.defaultBlock
        static let window = hour * 2, shortBudget = 45, split = hour + half
        static let one = 1, two = 2, three = 3
        static let start = PlanCapacitySettings().workdayStart
    }
    private typealias F = Fixture
    private let origin: Date
    init() throws {
        let day = try WeekPolicy.decode(F.baseDay)
        origin = try #require(F.start.exactDate(on: day))
    }

    private func time(_ minutes: Int, offset: Int = .zero) throws -> Date {
        let start = try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: origin))
        return start.addingTimeInterval(TimeInterval(minutes) * F.minute)
    }

    private func day(_ length: Int, offset: Int = .zero, budget: Int? = nil) throws -> GanttSlotPlan.Day {
        let gap = DateInterval(start: try time(.zero, offset: offset), end: try time(length, offset: offset))
        return .init(gaps: [gap], availableMinutes: budget ?? length)
    }

    private func select(_ days: [GanttSlotPlan.Day], _ minutes: Int, limit: Int = F.one, at placement: Date? = nil,
                        window: SmartSlotPlan.Window? = nil, now: Date? = nil, split: Bool = false) throws -> [DateInterval] {
        let domain = try window ?? SmartSlotPlan.Window(start: origin, end: time(.zero, offset: F.three))
        return try RemainingSlotSelection.slots(days: days, minutes: minutes, window: domain,
            now: now ?? origin, options: .init(mode: split ? .split : .automatic),
            availableParts: limit, placement: placement)
    }

    @Test("按整分钟落在空档内部，不自动改动拖放时刻")
    func exactPlacement() throws {
        let days = try [day(F.window)]
        let expected = DateInterval(start: try time(F.half), end: try time(F.split))
        #expect(try select(days, F.hour, at: expected.start) == [expected])
    }

    @Test("空档在半分钟处开始或结束，不向外取整")
    func partialSeconds() throws {
        let gap = DateInterval(start: origin.addingTimeInterval(F.halfMinute),
                               end: try time(F.hour).addingTimeInterval(F.halfMinute))
        let days = [GanttSlotPlan.Day(gaps: [gap], availableMinutes: F.hour)]
        let expected = DateInterval(start: try time(F.one), end: try time(F.hour))
        let duration = F.hour - F.one
        for start in [origin, gap.start] {
            #expect(throws: Problem.self) { try select(days, duration, at: start) }
        }
        #expect(try select(days, duration, at: expected.start) == [expected])
        #expect(throws: Problem.self) { try select(days, F.hour, at: expected.start) }
    }

    @Test("拖放不能落在过去、越过截止日、超过余量或跨午夜")
    func placementBounds() throws {
        let days = try [day(F.window, budget: F.shortBudget)]
        let window = SmartSlotPlan.Window(start: origin, end: try time(F.hour))
        #expect(throws: Problem.self) { try select(days, F.half, at: origin, now: time(F.half)) }
        #expect(throws: Problem.self) { try select(days, F.half, at: time(F.shortBudget), window: window) }
        #expect(throws: Problem.self) { try select(days, F.hour, at: origin) }
        let midnight = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: origin)?.end)
        let start = midnight.addingTimeInterval(-TimeInterval(F.half) * F.minute)
        let gap = DateInterval(start: start, duration: TimeInterval(F.hour) * F.minute)
        let spanning = [GanttSlotPlan.Day(gaps: [gap], availableMinutes: F.hour)]
        #expect(throws: Problem.self) { try select(spanning, F.hour, at: start) }
    }

    @Test("短时段按实际分钟数补排")
    func shortContinuous() throws {
        let minutes = PlanSchedulePart.minutesRange.lowerBound
        let expected = DateInterval(start: origin, end: try time(minutes))
        #expect(try select([day(F.window)], minutes) == [expected])
    }

    @Test("选择完整的跨天分段方案")
    func completeSplit() throws {
        let days = try [day(F.hour), day(F.hour, offset: F.one)]
        let result = try select(days, F.split, limit: F.two, split: true)
        #expect(result.count == F.two)
        #expect(result.reduce(.zero) { $0 + $1.duration } == TimeInterval(F.split) * F.minute)
        let first = try #require(result.first)
        let last = try #require(result.last)
        #expect(first.end <= last.start)
    }

    @Test("每日共享预算不足或者多日合计空档不足时不取部分结果")
    func incompleteSplit() throws {
        let days = try [day(F.shortBudget), day(F.half, offset: F.one)]
        #expect(throws: Problem.self) { try select(days, F.split, limit: F.two, split: true) }
        let gaps = [DateInterval(start: origin, end: try time(F.hour)),
                    DateInterval(start: try time(F.split), end: try time(F.window))]
        let sameDay = [GanttSlotPlan.Day(gaps: gaps, availableMinutes: F.hour)]
        #expect(throws: Problem.self) { try select(sameDay, F.split, limit: F.two, split: true) }
    }

    @Test("补排段数不能突破留给本次的上限")
    func partLimit() throws {
        let days = try (.zero..<F.three).map { try day(F.half, offset: $0) }
        #expect(throws: Problem.self) { try select(days, F.split, limit: F.two, split: true) }
        let result = try select(days, F.split, limit: F.three, split: true)
        #expect(result.count == F.three)
        #expect(result.reduce(.zero) { $0 + $1.duration } == TimeInterval(F.split) * F.minute)
    }

    @Test("拒绝非法时间范围、时长及段数")
    func invalidInputs() throws {
        let days = try [day(F.window)]
        for end in [origin, try time(-F.one)] {
            let window = SmartSlotPlan.Window(start: origin, end: end)
            #expect(throws: Problem.self) { try select(days, F.half, window: window) }
        }
        for invalid in [Int.min, .zero, Int.max] {
            #expect(throws: Problem.self) { try select(days, invalid) }
            #expect(throws: Problem.self) { try select(days, F.half, limit: invalid) }
        }
    }
}
