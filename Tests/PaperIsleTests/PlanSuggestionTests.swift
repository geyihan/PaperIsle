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

    private enum HyphenSample {
        static let ordinary = [
            "01-05", "06-10", "11-15", " 01-05 ", "1-5",
            "第01-05节", "课程第1-5讲", "第 01-05 节", "01-05节", "1-5讲",
            "章节01-05", "编号01-05", "01-05单元", "Chapter 1-5", "Section 01-05",
            "A01-05", "01-05A", "CH01-05", "v01-05", "EP1-5", "A01-05 复盘",
            "02-30 学习", "13-01 学习", "00-10 学习", "04-31 学习"
        ]
        static let sequence = ["01-05", "06-10", "11-15"]
        static let parentTitle = "序列父项"
        static let ambiguous = "06-10 学习"
        static let ambiguousClock = "06-10 下午三点 学习"
        static let cleaned = "学习"
        static let chapterWithDate = "第01-05节 明天复习"
        static let chapterWithDateCleaned = "第01-05节 复习"
        static let multiHyphen = "01-05 06-10 学习"
    }

    @Test("纯短横线编号、章节、字母编号和无效日期保持普通文字")
    func ordinaryHyphenRanges() throws {
        for text in HyphenSample.ordinary {
            #expect(NaturalDateParser.parse(text, referenceDate: now) == nil)
        }
        let mixed = try #require(NaturalDateParser.parse(HyphenSample.chapterWithDate, referenceDate: now))
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: now))
        #expect(!mixed.requiresConfirmation && !mixed.ambiguous)
        #expect(mixed.cleanedTitle == HyphenSample.chapterWithDateCleaned && mixed.plannedDay == tomorrow)
        let multi = try #require(NaturalDateParser.parse(HyphenSample.multiHyphen, referenceDate: now))
        #expect(multi.ambiguous && !multi.hasStructuredFields && !multi.requiresConfirmation)
        var row = try draft()
        row.title = HyphenSample.multiHyphen
        #expect(throws: Error.self) { try row.apply(multi, now: now) }
    }

    @Test("纯数字序列子任务及连续同级提交保留标题、日期和父级")
    func numericSequenceSiblings() throws {
        let parent = PlanItem(title: HyphenSample.parentTitle, planned: now)
        let firstRequest = PlanCreationRequest(version: UUID(), day: parent.planned,
                                               insertion: LocalInsertion(anchor: parent, kind: .child))
        var firstDraft = try InlineTaskDraft.prepare(firstRequest, items: [parent], preferences: .init(),
                                                     catalog: nil, enabled: false, pending: false)
        firstDraft.title = HyphenSample.sequence[0]
        let first = try firstDraft.submitting(at: now).checkedLocal()
        #expect(first.title == HyphenSample.sequence[0])
        #expect(first.planned == now && first.localParentID == parent.id)

        var items = [parent, first]
        var anchor = first
        for label in HyphenSample.sequence.dropFirst() {
            let request = PlanCreationRequest(version: UUID(), day: anchor.planned,
                                              insertion: LocalInsertion(anchor: anchor, kind: .sibling))
            var sibling = try InlineTaskDraft.prepare(request, items: items, preferences: .init(),
                                                      catalog: nil, enabled: false, pending: false)
            sibling.title = label
            let saved = try sibling.submitting(at: now).checkedLocal()
            #expect(saved.title == label && saved.planned == now && saved.localParentID == parent.id)
            items.append(saved)
            anchor = saved
        }
    }

    @Test("独立短横线日期默认保留，显式应用生效，清晰日期与中文时刻兼容")
    func hyphenConfirmationAndClearDates() throws {
        let expectedJune = try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2026, month: 6, day: 10)))
        let expectedJan = try WeekPolicy.decode("2026-01-05")
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: now))

        var row = try draft()
        row.title = HyphenSample.ambiguous
        let match = try #require(row.suggestion(at: now))
        #expect(match.requiresConfirmation && !match.ambiguous && match.hasStructuredFields)
        #expect(match.cleanedTitle == HyphenSample.cleaned && match.plannedDay == expectedJune)

        let submitted = try row.submitting(at: now)
        #expect(submitted.title == HyphenSample.ambiguous && submitted.planned == now)

        row.ignore(match)
        #expect(row.suggestion(at: now) == nil)

        row = try draft()
        row.title = HyphenSample.ambiguous
        row.setSchedule(nil)
        #expect(row.conflicts(with: match))
        let manual = try row.submitting(at: now)
        #expect(manual.title == HyphenSample.ambiguous && manual.planned == nil)

        try row.apply(match, now: now)
        #expect(row.title == HyphenSample.cleaned && row.planned == expectedJune)

        let chineseClock = try #require(QuickCaptureTask.suggestion(HyphenSample.ambiguousClock, at: now))
        #expect(chineseClock.requiresConfirmation && !chineseClock.ambiguous && chineseClock.hasStructuredFields)
        #expect(chineseClock.matchedFragments == ["06-10", "下午三点"])
        #expect(chineseClock.plannedDay == expectedJune && chineseClock.plannedClock == PlanClock(hour: 15, minute: 0))

        for (input, expected) in [("01/05 学习", expectedJan), ("1月5日 学习", expectedJan), ("明天 学习", tomorrow)] {
            var clear = try draft()
            clear.title = input
            let clearMatch = try #require(clear.suggestion(at: now))
            #expect(!clearMatch.requiresConfirmation && !clearMatch.ambiguous)
            let applied = try clear.submitting(at: now)
            #expect(applied.title == HyphenSample.cleaned && applied.planned == expected)
        }
    }
}
