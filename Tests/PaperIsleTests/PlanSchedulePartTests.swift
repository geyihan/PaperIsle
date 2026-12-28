import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("统一任务的分段排期与用时边界")
struct PlanSchedulePartTests {
    private enum Sample {
        static let day = "2026-12-28"
        static let start = PlanClock(hour: 9, minute: .zero)
        static let adjacent = PlanClock(hour: 9, minute: 30)
        static let quarter = 15, half = 30, hour = PlanClock.minutesPerHour
        static let estimate = hour + half
        static let title = "课程练习"
        static let zone = "America/New_York"
        static let homeZone = "America/Phoenix"
        static let spring = DateComponents(year: 2026, month: 3, day: 8)
        static let fall = DateComponents(year: 2026, month: 11, day: 1)
    }

    private let first: PlanSchedulePart
    private let adjacent: PlanSchedulePart
    private let next: PlanSchedulePart

    init() throws {
        let day = try WeekPolicy.decode(Sample.day)
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: day))
        first = .init(day: day, clock: Sample.start, minutes: Sample.half)
        adjacent = .init(day: day, clock: Sample.adjacent, minutes: Sample.half)
        next = .init(day: tomorrow, clock: Sample.start, minutes: Sample.half)
    }

    @Test("乱序和非日首输入归一，剩余估时不扣实际用时，删除首段后镜像随之移动")
    func canonicalEdits() throws {
        let task = PlanItem(title: Sample.title, status: .doing, original: first.day,
                            estimatedMinutes: Sample.estimate, actualMinutes: Sample.quarter)
        var item = task
        var timedDay = first
        timedDay.day = try first.interval().start
        try item.setScheduleParts([next, timedDay])
        try item.validate()
        #expect(item.scheduleParts == [first, next])
        #expect(item.planned == first.day && item.plannedClock == first.clock)
        #expect(item.scheduledPartMinutes == Sample.hour)
        #expect(item.remainingPartMinutes == Sample.half)
        try item.setScheduleParts([next, adjacent, first])
        #expect(item.scheduleParts == [first, adjacent, next])
        #expect(item.remainingPartMinutes == Int.zero)
        try item.setScheduleParts([next])
        #expect(item.planned == next.day && item.plannedClock == next.clock)
        #expect(item.scheduleParts == [next])
        try item.setScheduleParts([])
        #expect(item == task)
    }

    @Test("无估时的 Markdown 任务保留原文和来源，编解码保持分段身份，旧数据不补段")
    func markdownAndLegacy() throws {
        let task = PlanItem(title: Sample.title, origin: .markdown, planned: first.day,
                            key: EntryKey(library: UUID(), document: UUID()),
                            markdown: PlanMarkdown(line: 1, text: Sample.title, heading: nil), plannedClock: first.clock)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var item = try decoder.decode(PlanItem.self, from: encoder.encode(task))
        try item.validate()
        #expect(item.scheduleParts == nil && item.scheduledPartMinutes == .zero)
        try item.setScheduleParts([first, next])
        #expect(item.estimatedMinutes == nil && item.remainingPartMinutes == nil)
        #expect(item.key == task.key && item.markdown == task.markdown)
        let restored = try decoder.decode(PlanItem.self, from: encoder.encode(item))
        try restored.validate()
        #expect(restored == item)
    }

    @Test("交叠、重复身份、估时不足及数值越界均拒绝整次修改")
    func invalidEditsAreAtomic() throws {
        var item = PlanItem(title: Sample.title, estimatedMinutes: Sample.hour)
        try item.setScheduleParts([first])
        let original = item
        let duplicate = PlanSchedulePart(id: first.id, day: next.day, clock: next.clock, minutes: next.minutes)
        let overlap = PlanSchedulePart(day: first.day, clock: first.clock, minutes: Sample.quarter)
        let badClock = PlanSchedulePart(day: first.day, clock: .init(hour: .max, minute: .max), minutes: Sample.half)
        let badDay = PlanSchedulePart(day: Date(timeIntervalSinceReferenceDate: .nan),
                                      clock: first.clock, minutes: Sample.half)
        for invalid in [[first, overlap], [first, duplicate], [first, adjacent, next], [badDay], [badClock]] {
            #expect(throws: Problem.self) { try item.setScheduleParts(invalid) }
            #expect(item == original)
        }
        for minutes in [Int.min, .zero, PlanClock.minutesPerDay + 1, Int.max] {
            var invalid = first
            invalid.minutes = minutes
            #expect(throws: Problem.self) { try item.setScheduleParts([invalid]) }
            #expect(item == original)
        }
    }

    @Test("分段数允许到上限，超出一段、里程碑、跨日工期、OmniFocus 均不可写")
    func limitsAndOrigins() throws {
        let parts = (0..<PlanSchedulePart.maximumCount).map { minute in
            PlanSchedulePart(day: first.day,
                             clock: .init(hour: minute / Sample.hour, minute: minute % Sample.hour),
                             minutes: PlanSchedulePart.minutesRange.lowerBound)
        }
        var item = PlanItem(title: Sample.title)
        try item.setScheduleParts(parts)
        #expect(item.scheduleParts == parts)
        #expect(throws: Problem.self) { try item.setScheduleParts(parts + [next]) }
        for original in [PlanItem(title: Sample.title, milestone: true),
                         PlanItem(title: Sample.title, durationDays: 2),
                         PlanItem(title: Sample.title, origin: .omniFocus, remoteID: "sample_1")] {
            var candidate = original
            #expect(throws: Problem.self) { try candidate.setScheduleParts([first]) }
            #expect(candidate == original)
        }
    }

    @Test("持久化数据必须非空、按时序排列且与首段镜像一致")
    func invalidArchive() throws {
        var item = PlanItem(title: Sample.title)
        try item.setScheduleParts([first, adjacent, next])
        let valid = item
        item.plannedClock = adjacent.clock
        #expect(throws: Problem.self) { try item.validate() }
        item = valid
        item.planned = next.day
        #expect(throws: Problem.self) { try item.validate() }
        item = valid
        item.scheduleParts = [first, next, adjacent]
        #expect(throws: Problem.self) { try item.validate() }
        item.scheduleParts = []
        #expect(throws: Problem.self) { try item.validate() }
    }

    @Test("准点结束允许，精确截止核对尾段，仅日期截止包含当天，午夜之后必须另开一段")
    func deadlines() throws {
        var item = PlanItem(title: Sample.title, due: try first.interval().end)
        try item.setScheduleParts([first])
        #expect(throws: Problem.self) { try item.setScheduleParts([first, adjacent]) }
        var last = PlanSchedulePart(day: first.day, clock: .init(hour: PlanClock.maxHour, minute: Sample.half),
                                    minutes: Sample.half)
        item.due = first.day
        try item.setScheduleParts([first, last])
        #expect(last.endLabel == "24:00")
        #expect(try last.interval().end == next.day)
        #expect(throws: Problem.self) { try item.setScheduleParts([last, next]) }
        last.minutes += 1
        #expect(throws: Problem.self) { try last.interval() }
    }

    @Test("夏令时跳跃和折返的起点、终点及跨越时段均拒绝，当天其他时段可用")
    func timeTransitions() throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: Sample.zone))
        for (components, transition) in [(Sample.spring, 2), (Sample.fall, 1)] {
            let day = try #require(calendar.date(from: components))
            let ambiguous = PlanClock(hour: transition, minute: Sample.half)
            let before = PlanClock(hour: transition - 1, minute: Sample.half)
            for (clock, minutes) in [(ambiguous, Sample.half), (before, Sample.hour), (before, Sample.hour * 2)] {
                let part = PlanSchedulePart(day: day, clock: clock, minutes: minutes)
                #expect(throws: Problem.self) { try part.interval(calendar: calendar) }
            }
            let normal = PlanSchedulePart(day: day, clock: Sample.start, minutes: Sample.hour)
            let duration = TimeInterval(Sample.hour) * GanttSlotPlan.secondsPerMinute
            #expect(try normal.interval(calendar: calendar).duration == duration)
        }
    }

    @Test("旅行后旧分段按保存时区校验，异地夏令时缺口仍禁止新排期")
    func travel() throws {
        var home = PlanPolicy.calendar, away = PlanPolicy.calendar
        home.timeZone = try #require(TimeZone(identifier: Sample.homeZone))
        away.timeZone = try #require(TimeZone(identifier: Sample.zone))
        let day = try #require(home.date(from: Sample.spring))
        let clock = PlanClock(hour: 2, minute: Sample.half)
        let part = PlanSchedulePart(day: day, clock: clock, minutes: Sample.quarter)
        var item = PlanItem(title: Sample.title, due: day)
        try item.setScheduleParts([part], calendar: home)
        let data = try JSONEncoder().encode(item)
        var restored = try JSONDecoder().decode(PlanItem.self, from: data)
        try restored.validateStoredParts()
        try restored.validate()
        #expect(throws: Problem.self) { try part.interval(calendar: away) }
        #expect(throws: Problem.self) { try restored.setScheduleParts([part], calendar: away) }
        #expect(restored == item)
    }
}
