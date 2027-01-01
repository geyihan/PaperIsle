import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("快速捕获中的中文时刻")
struct QuickCaptureTaskTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let title = "整理两份第三季度数据"
        static let relative = "明天", duration = " 30分钟"
        static let half = "上午九点半", afternoon = "下午两点", noon = "中午十二点"
        static let ambiguous = "明天或后天", numeric = "10:30", separator = " "
        static let durationMinutes = 30
        static let clocks = [(half, PlanClock(hour: 9, minute: 30)),
                             (afternoon, PlanClock(hour: 14, minute: .zero)),
                             (noon, PlanClock(hour: 12, minute: .zero)),
                             (numeric, PlanClock(hour: 10, minute: 30))]
        static let invalid = ["", "  ", "无效\n任务", String(repeating: "甲", count: PlanPolicy.maxTitle + 1)]
    }

    @Test("只替换时刻中的数字，保留标题、原始识别片段和普通数字时刻")
    func chineseClocks() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        for (phrase, expected) in Sample.clocks {
            let line = Sample.relative + phrase + Sample.title + Sample.duration
            let match = try #require(QuickCaptureTask.suggestion(line, at: day))
            #expect(match.plannedClock == expected && match.estimatedMinutes == Sample.durationMinutes)
            #expect(match.cleanedTitle == Sample.title)
            #expect(match.matchedFragments.contains(phrase))
        }
        let only = try #require(QuickCaptureTask.suggestion(Sample.half, at: day))
        #expect(only.cleanedTitle == Sample.half && only.plannedDay == nil)
        #expect(QuickCaptureTask.suggestion(Sample.title, at: day) == nil)
    }

    @Test("冲突日期或时刻不会丢失原文，无效输入不触发识别")
    func conflicts() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        for phrase in [Sample.ambiguous + Sample.half, Sample.afternoon + Sample.separator + Sample.numeric] {
            let line = phrase + Sample.title
            let match = try #require(QuickCaptureTask.suggestion(line, at: day))
            #expect(match.ambiguous && !match.hasStructuredFields && match.cleanedTitle == line)
        }
        for text in Sample.invalid { #expect(QuickCaptureTask.suggestion(text, at: day) == nil) }
        #expect(QuickCaptureTask.suggestion(Sample.half, at: .distantPast) == nil)
    }
}
