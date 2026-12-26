import Foundation
import Testing
@testable import PaperIsle

@Suite("行内排期和原文保护")
struct PlanSuggestionTests {
    let now: Date
    init() throws { now = try WeekPolicy.decode("2026-12-28") }

    private func draft() throws -> InlineTaskDraft {
        try InlineTaskDraft.prepare(.init(version: UUID(), day: now), items: [], preferences: .init(),
                                    catalog: nil, enabled: false, pending: false)
    }

    @Test("保留片段后续写、添加新时长、移除和重新输入")
    func ignored() throws {
        var row = try draft()
        row.title = "明天整理资料"
        row.ignore(try #require(row.suggestion(at: now)))
        row.title += "和笔记"
        #expect(row.suggestion(at: now) == nil)
        row.title += " 30分钟"
        let copy = try row.submitting(at: now)
        #expect(copy.title == "明天整理资料和笔记" && copy.estimatedMinutes == 30)
        #expect(copy.planned == row.planned)
        row.title = "后天整理资料"
        #expect(row.suggestion(at: now)?.matchedFragments == ["后天"])
        row.title = "明天整理资料"
        #expect(row.suggestion(at: now)?.matchedFragments == ["明天"])
    }

    @Test("已忽略的长片段不会被再次拆解，重复日期也不被清理")
    func rangeProtection() {
        for token in ["明天", "+1m", "2027年2月1日", "下午3点", "14:30", "半小时", "30分钟"] {
            #expect(NaturalDateParser.parse("\(token) 整理 \(token)", referenceDate: now, ignoring: [token]) == nil)
        }
    }

    @Test("手选和主动清空都优先于回车，显式填入才允许覆盖", arguments: [true, false])
    func manual(clear: Bool) throws {
        var row = try draft()
        row.title = "明天 14:30 复盘"
        row.setSchedule(clear ? nil : now)
        let copy = try row.submitting(at: now)
        #expect(copy.planned == row.planned && copy.title == row.title)
        #expect(copy.plannedClock == nil)
        let match = try #require(row.suggestion(at: now))
        try row.apply(match, now: now)
        #expect(row.planned == match.plannedDay && row.title == "复盘")
        #expect(row.plannedClock == PlanClock(hour: 14, minute: 30))
        row.setSchedule(nil)
        #expect(try row.checkedLocal().plannedClock == nil)
    }

    @Test("手动时长、歧义及保存失败时保留原输入")
    func rawInput() throws {
        var row = try draft()
        row.title = "明天 后天 校对"
        #expect(try row.submitting(at: now).title == row.title)
        row.title = "校对 30分钟"
        let proposed = try row.submitting(at: now)
        #expect(proposed.estimatedMinutes == 30 && proposed.title == "校对")
        #expect(row.title == "校对 30分钟" && row.estimatedMinutes == nil)
        row.setEstimate(45)
        #expect(try row.submitting(at: now).estimatedMinutes == 45)
        row.setEstimate(nil)
        #expect(try row.submitting(at: now).estimatedMinutes == nil)
    }
}
