import Foundation
import Testing
@testable import PaperIsle

@Suite("周复盘输出与授权")
struct ReviewReportTests {
    private func monday() throws -> Date {
        try #require(PlanPolicy.calendar.date(from: DateComponents(year: 2024, month: 4, day: 1)))
    }

    @Test func schedulePreviewAndSubsequentCompletionDoNotRewriteSnapshot() throws {
        let start = try monday()
        let calendar = PlanPolicy.calendar
        let today = try #require(calendar.date(byAdding: .day, value: 2, to: start))
        let task = PlanItem(title: "排期预览", planned: start)
        let live = try WeekInsights(start: start, now: today, items: [task], saved: nil, workScope: .init(), catalog: nil)
        #expect(live.snapshot == nil && live.notes == nil && live.canSchedule)
        let staged = try live.board.preview(.init(selected: [task.id]))
        #expect(staged.changed.isEmpty && staged.waiting.map(\.id) == [task.id])
        let frozen = try WeekSnapshot.capture(items: [task], start: start, at: start)
        var updated = task
        updated.status = .done
        updated.completed = today
        let after = try WeekInsights(start: start, now: today, items: [updated], saved: frozen, workScope: .init(), catalog: nil)
        #expect(after.snapshot?.finished == 0 && after.facts.finished == 1)
        #expect(after.candidates.isEmpty && after.remaining.isEmpty)
        #expect(throws: (any Error).self) { try after.board.preview(.init(selected: [task.id])) }
    }

    @Test func movesAreBoundedByOccurrenceTime() throws {
        let start = try monday()
        let now = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: start))
        let prior = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        let expected = PlanMove(from: start, to: next, reason: "本周调整", at: now)
        let events = [PlanMove(from: nil, to: start, reason: "首次", at: start),
                      PlanMove(from: prior, to: start, reason: "之前", at: prior), expected,
                      PlanMove(from: next, to: start, reason: "未来", at: now.addingTimeInterval(1))]
        let item = PlanItem(title: "调整", planned: next, moves: events)
        let live = try WeekInsights(start: start, now: now, items: [item], saved: nil, workScope: .init(), catalog: nil)
        #expect(live.moves == [expected])
        #expect(live.facts.upcoming.map(\.id) == [item.id])
    }

    @Test func explicitFieldsAndIndependentHistory() throws {
        let day = try monday()
        let next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
        var completed = PlanItem(title: "受限明细", status: .done, planned: day, completed: day)
        completed.note = "任务备注不传递"
        completed.moves = [.init(from: next, to: day, reason: "改期细节", at: day)]
        let items = [completed, PlanItem(title: "未完成内容", planned: day, due: day),
                     PlanItem(title: "未来内容", planned: next)]
        var saved = try WeekSnapshot.capture(items: items, start: day, at: day)
        saved.notes.summary = "快照文字"
        let review = try WeekInsights(start: day, now: day, items: items, saved: saved, workScope: .init(), catalog: nil)
        #expect(review.conflicts == [items[1].id] && !review.canSchedule)
        let context = ReportContext(kind: .retrospective, date: day, filter: .init())
        let page = try PeriodPage(review: review, context: context)
        let rule = try page.report(draft: .init(highlights: []), layout: nil)
        let details = ["受限明细", "未完成内容", "未来内容", "改期细节", "快照文字"]
        for text in details { #expect(!rule.body.contains(text)) }
        let draft = PeriodDraft(summary: "手写内容", highlights: [completed.reviewIdentity], includeNext: true,
                                includeOverdue: true, includeMoves: true, includeNotes: true)
        let full = try page.report(draft: draft, layout: nil)
        for text in details { #expect(full.body.contains(text)) }
        #expect(!full.body.contains(completed.note))
        let reduced = ReportLayout(name: "复核", title: "复盘", audience: .team,
                                   blocks: [.init(field: .summary, heading: "个人")])
        let brief = try page.report(draft: draft, layout: reduced)
        #expect(brief.body.contains(draft.summary))
        for text in details { #expect(!brief.body.contains(text)) }
        let entry = ReportEntry(context: context, source: .init(plan: ReportSourceStamp.digest(nil)),
                                content: .period(draft), composition: "整理稿", snapshot: full.markdown)
        try entry.validate()
        #expect(entry.manual == draft.summary)
        let edited = try full.withReviewText("## 完成率 999%")
        #expect(edited.body.hasPrefix(full.body) && edited.body.contains(ReviewUI.appendix))
        #expect(!edited.body.contains("\n## 完成率 999%"))
        let rechecked = try entry.rechecked(plan: ReportSourceStamp.digest(Data([1])))
        #expect(rechecked.manual == draft.summary)
        #expect(rechecked.snapshot == nil && rechecked.composition == nil)
        #expect(rechecked.content == .period(.init(summary: draft.summary, highlights: [])))
        #expect(throws: (any Error).self) { try page.report(draft: .init(highlights: [UUID()]), layout: nil) }
    }

    @Test func removedOrMovedTasksDoNotRestoreSnapshotNotes() throws {
        let day = try monday()
        let item = PlanItem(title: "隐藏", planned: day, project: .init(id: "private", path: ["项目"]))
        var saved = try WeekSnapshot.capture(items: [item], start: day, at: day)
        saved.notes.problems = "隐藏复盘文字"
        let restricted = PlanWorkScope(excludedProjects: ["private"])
        for rows in [[item], []] {
            let scope = rows.isEmpty ? PlanWorkScope() : restricted
            let page = try WeekInsights(start: day, now: day, items: rows, saved: saved, workScope: scope, catalog: nil)
            #expect(page.snapshot?.total == 0 && page.notes == nil)
            #expect(page.candidates.isEmpty && page.facts.planned == 0)
            #expect(throws: (any Error).self) { try page.report(draft: .init(includeNotes: true), layout: nil) }
        }
        let missing = PlanWorkScope(includedFolders: ["gone"])
        #expect(throws: (any Error).self) {
            try WeekInsights(start: day, now: day, items: [item], saved: saved, workScope: missing, catalog: nil)
        }
    }
}
