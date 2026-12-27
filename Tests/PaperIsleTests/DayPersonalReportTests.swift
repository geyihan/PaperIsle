import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("收尾统计和个人日报")
struct DayPersonalReportTests {
    private enum Sample {
        static let date = "2026-12-21"
        static let reading = "阅读第六章", practice = "练习题", review = "复习错题"
        static let study = "学习", work = "项目进度", draft = "未定时间的笔记"
        static let title = "[自学](lesson)", note = "个人备注", source = "原文中的补充信息"
        static let estimate = 25, actual = 42, partial = 10, line = 1
        static let single = 1, pair = 2
    }

    private let day: Date, next: Date

    init() throws {
        let date = try WeekPolicy.decode(Sample.date)
        day = date
        next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: date))
    }

    private func snapshot(_ items: [PlanItem], on date: Date, selected: Set<String> = [],
                          source: PlanOrigin? = nil) throws -> DayRoutineModel.EveningSnapshot {
        try DayRoutineModel.eveningSummary(in: items, today: date, catalog: nil, preferences: .init(),
            filter: .init(scope: .day, focus: date, source: source, selected: selected))
    }

    @Test("次日零点补完只归入次日成果，计划进度仍归入排期日")
    func midnightCompletion() throws {
        let task = PlanItem(title: Sample.reading, status: .done, planned: day, completed: next,
                            estimatedMinutes: Sample.estimate, actualMinutes: Sample.actual)
        let scheduled = try snapshot([task], on: day)
        #expect(scheduled.plan.finished == Sample.single && scheduled.plan.total == Sample.single)
        #expect(scheduled.completedToday.isEmpty && scheduled.remainingToday.isEmpty)
        #expect(scheduled.completedElsewhere == [task] && scheduled.unknownCompletions.isEmpty)
        #expect(scheduled.totalEstimatedMinutes == Sample.estimate && scheduled.totalActualMinutes == .zero)
        let scheduledReport = try scheduled.personalReport().markdown
        #expect(scheduledReport.contains(MarkdownFormat.section.rawValue + DayReportText.elsewhere))
        #expect(!scheduledReport.contains(MarkdownFormat.section.rawValue + DayReportText.completed))

        let completed = try snapshot([task], on: next)
        #expect(completed.plan.total == .zero && completed.catchUp == Sample.single)
        #expect(completed.completedToday == [task] && completed.completedElsewhere.isEmpty)
        #expect(completed.totalEstimatedMinutes == .zero && completed.totalActualMinutes == Sample.actual)
        #expect(try completed.personalReport().markdown.contains(task.title))

        let early = PlanItem(title: Sample.practice, status: .done, planned: next, completed: day)
        let result = try snapshot([early], on: day)
        #expect(result.early == Sample.single && result.catchUp == .zero && result.unscheduled == .zero)
        #expect(result.recordedCount == .zero && result.plan.total == .zero)
        #expect(result.recordedText == DayReportText.noRecord && result.estimateText == DayReportText.noEstimate)
    }

    @Test("临时和未排期成果只计实际完成，取消与未完任务的累计用时不计入")
    func separateTotals() throws {
        let extra = PlanItem(title: Sample.practice, status: .done, planned: day, completed: day, extra: true,
                             estimatedMinutes: Sample.estimate, actualMinutes: Sample.actual)
        let free = PlanItem(title: Sample.draft, status: .done, completed: day, actualMinutes: Sample.partial)
        let remaining = PlanItem(title: Sample.reading, status: .doing, planned: day,
                                 estimatedMinutes: Sample.estimate, actualMinutes: Sample.partial)
        let cancelled = PlanItem(title: Sample.work, status: .cancelled, planned: day,
                                 estimatedMinutes: Sample.estimate, actualMinutes: Sample.partial)
        let data = try snapshot([extra, free, remaining, cancelled], on: day)
        #expect(data.plan.total == Sample.single && data.plan.finished == .zero)
        #expect(data.remainingToday == [remaining] && data.unscheduled == Sample.single)
        #expect(Set(data.completedToday.map(\.id)) == [extra.id, free.id])
        #expect(data.estimatedCount == Sample.single && data.recordedCount == Sample.pair)
        #expect(data.totalEstimatedMinutes == Sample.estimate)
        #expect(data.totalActualMinutes == Sample.actual + Sample.partial)
        let text = try data.personalReport().markdown
        #expect(text.contains(extra.title) && text.contains(free.title) && text.contains(remaining.title))
        #expect(!text.contains(cancelled.title))
    }

    @Test("未接入 OmniFocus 也可按标签和来源导出，Markdown 未知完成时间单列且无备注原文")
    func scopedPersonalReport() throws {
        let study = try PlanFacet.local(Sample.study)
        let local = PlanItem(title: Sample.title, status: .done, planned: day, completed: day,
                             tags: [study], note: Sample.note)
        let key = EntryKey(library: UUID(), document: UUID())
        let unknown = PlanItem(title: Sample.review, origin: .markdown, status: .done, planned: day,
                               key: key, tags: [study],
                               markdown: .init(line: Sample.line, text: Sample.source, heading: nil),
                               actualMinutes: Sample.actual)
        let omitted = PlanItem(title: Sample.work, status: .done, planned: day, completed: day)
        let items = [local, unknown, omitted]
        let data = try snapshot(items, on: day, selected: [study.id])
        #expect(data.plan.total == Sample.pair && data.plan.finished == Sample.pair)
        #expect(data.completedToday == [local] && data.unknownCompletions == [unknown])
        #expect(data.completedElsewhere.isEmpty && data.totalActualMinutes == .zero)
        let report = try data.personalReport()
        #expect(report.title.contains(Sample.date))
        #expect(report.markdown.contains(ClippingMarkdown.literal(local.title)))
        #expect(report.markdown.contains(MarkdownFormat.section.rawValue + DayReportText.unknown))
        #expect(report.markdown.components(separatedBy: unknown.title).count == Sample.pair)
        for excluded in [local.title, Sample.note, Sample.source, omitted.title, key.document.uuidString] {
            #expect(!report.markdown.contains(excluded))
        }
        let localOnly = try snapshot(items, on: day, selected: [study.id], source: .local)
        #expect(localOnly.completedToday == [local] && localOnly.unknownCompletions.isEmpty)
        #expect(try !localOnly.personalReport().markdown.contains(unknown.title))
    }

    @Test("隐藏暂不可用的后续任务，已失效的标签筛选不能扩大到全计划")
    func restrictedScope() throws {
        let study = try PlanFacet.local(Sample.study)
        let prerequisite = PlanItem(title: Sample.reading, planned: day)
        let blocked = PlanItem(title: Sample.practice, planned: day, tags: [study])
        let items = [prerequisite, blocked]
        let dependency = PlanDependency(predecessorID: prerequisite.id, successorID: blocked.id)
        let filter = PlanFilter(scope: .day, focus: day, hideUnavailable: true)
        let result = try DayRoutineModel.eveningSummary(in: items, today: day, catalog: nil,
            preferences: .init(), filter: filter, dependencies: [dependency])
        #expect(result.remainingToday == [prerequisite] && result.plan.total == Sample.single)
        #expect(try !result.personalReport().markdown.contains(blocked.title))
        #expect(throws: Problem.self) {
            try DayRoutineModel.eveningSummary(in: items, today: day, catalog: nil,
                preferences: .init(hidden: [study.id]), filter: .init(scope: .day, focus: day, selected: [study.id]))
        }
    }

    @Test("拒绝无效时间、重复任务和非法分钟数，空范围不生成日报")
    func invalidAndEmpty() throws {
        let invalidActual = PlanItem(title: Sample.reading, status: .done, planned: day, completed: day,
                                     actualMinutes: Int.max)
        let invalidEstimate = PlanItem(title: Sample.practice, planned: day, estimatedMinutes: .zero)
        for invalid in [invalidActual, invalidEstimate] {
            #expect(throws: Problem.self) { try snapshot([invalid], on: day) }
        }
        let task = PlanItem(title: Sample.work, planned: next)
        #expect(throws: Problem.self) { try snapshot([task, task], on: next) }
        #expect(throws: Problem.self) { try snapshot([], on: .distantPast) }
        let empty = try snapshot([task], on: day)
        #expect(throws: Problem.self) { try empty.personalReport() }
    }
}
