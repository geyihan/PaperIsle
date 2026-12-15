import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct PlanReportTests {
    // Use local calendar days so the boundary between Sunday and Monday is independent of UTC.
    private func day(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
        let parts = DateComponents(year: year, month: month, day: day)
        return try #require(PlanPolicy.calendar.date(from: parts))
    }

    private func report(_ items: [PlanItem], _ filter: PlanFilter, group: PlanGroup = .tag,
                        reasons: Bool = false) throws -> PlanReport {
        let page = try PlanProjection.make(items: items, preferences: .init(group: group), filter: filter)
        let result = try PlanReport.make(page: page, filter: filter, group: group, includeReasons: reasons)
        #expect(result.markdown == "# " + result.title + "\n\n" + result.body)
        #expect(!result.body.hasPrefix("# "))
        return result
    }

    @Test func crossYearWeekUsesPlannedDenominatorAndSeparatesExtras() throws {
        let monday = try day(2026, 12, 28), sunday = try day(2027, 1, 3)
        let next = try day(2027, 1, 4)
        let items = [
            PlanItem(title: "整理交接", status: .done, planned: monday, completed: sunday),
            PlanItem(title: "撤销演练", status: .cancelled, planned: sunday),
            PlanItem(title: "临时修订", status: .done, planned: monday, completed: monday, extra: true),
            PlanItem(title: "私密失联任务", origin: .omniFocus, planned: monday, remoteID: "gone", missing: true),
            PlanItem(title: "下周事项", planned: next)
        ]
        let result = try report(items, .init(focus: sunday))
        #expect(result.title.contains("周报"))
        let text = result.markdown
        for token in ["2026-12-28", "2027-01-03", "计划内完成 1/1", "计划完成率 100%", "临时完成 1"] {
            #expect(text.contains(token))
        }
        #expect(!text.contains("来源未找到") && !text.contains("私密失联任务") && !text.contains("下周事项"))
        let sections = text.components(separatedBy: "## 临时工作")
        try #require(sections.count == 2)
        #expect(sections[0].contains("整理交接") && !text.contains("撤销演练"))
        #expect(!sections[0].contains("临时修订") && sections[1].contains("临时修订"))
    }

    @Test func cancelledOnlyReviewsAreExportableButHiddenByDefault() throws {
        let date = try day(2026, 12, 14)
        let rows = [PlanItem(title: "原计划", status: .cancelled, planned: date),
                    PlanItem(title: "临时安排", status: .cancelled, planned: date, extra: true)]
        let standard = PlanFilter(focus: date)
        #expect(throws: Problem.self) { try report(rows, standard) }
        for filter in [PlanFilter(scope: .review, focus: date), PlanFilter(focus: date, showCancelled: true)] {
            let page = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
            #expect(page.stats.hasReportRows)
            let text = try report(rows, filter).body
            #expect(text.contains("计划完成率 —") && text.contains("已取消 2 项"))
            #expect(!text.contains("## 计划内任务") && !text.contains("## 临时工作"))
            let parts = text.components(separatedBy: "## 已取消任务")
            try #require(parts.count == 2)
            #expect(parts[1].contains("原计划") && parts[1].contains("临时安排"))
            #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: standard, group: .tag) }
        }
    }

    @Test func cancellationDetailsAreSeparateAndDoNotChangeWorkTotals() throws {
        let date = try day(2026, 12, 15)
        let items = [PlanItem(title: "收尾", status: .done, planned: date, completed: date),
                     PlanItem(title: "临时校对", planned: date, extra: true),
                     PlanItem(title: "撤销联调", status: .cancelled, planned: date),
                     PlanItem(title: "撤销修订", status: .cancelled, planned: date, extra: true)]
        let text = try report(items, .init(scope: .day, focus: date, showCancelled: true)).body
        let parts = text.components(separatedBy: "## 已取消任务")
        try #require(parts.count == 2)
        #expect(parts[0].contains("计划内完成 1/1") && parts[0].contains("临时完成 0/1"))
        #expect(!parts[0].contains("撤销") && parts[1].contains("撤销联调") && parts[1].contains("撤销修订"))
        #expect(!parts[1].contains("收尾") && !parts[1].contains("临时校对"))
    }

    @Test func dayAndMonthUseTheirOwnIntervalEvenWhenTheGridSpillsIntoAnotherMonth() throws {
        let start = try day(2024, 2, 1), leapDay = try day(2024, 2, 29), march = try day(2024, 3, 1)
        let items = [PlanItem(title: "月初工作", planned: start), PlanItem(title: "闰日工作", planned: leapDay),
                     PlanItem(title: "下月工作", planned: march)]
        let daily = try report(items, .init(scope: .day, focus: leapDay))
        let monthly = try report(items, .init(scope: .month, focus: leapDay))
        #expect(daily.title.contains("日报") && daily.filename.contains("2024-02-29"))
        #expect(daily.markdown.contains("闰日工作") && !daily.markdown.contains("月初工作"))
        #expect(monthly.title.contains("月报") && monthly.filename.contains("2024-02"))
        #expect(monthly.markdown.contains("月初工作") && monthly.markdown.contains("闰日工作"))
        #expect(!monthly.markdown.contains("下月工作"))
    }

    @Test func selectedSourceAndMultipleTagsAreAppliedBeforeExport() throws {
        let date = try day(2026, 12, 8)
        let a = PlanFacet(id: "tag_one", path: ["开发", "评审"])
        let b = PlanFacet(id: "tag_two", path: ["运维", "评审"])
        let items = [
            PlanItem(title: "联合验收", origin: .omniFocus, planned: date, tags: [a, b], remoteID: "privateRef"),
            PlanItem(title: "单项验收", origin: .omniFocus, planned: date, tags: [a], remoteID: "privateOther"),
            PlanItem(title: "未选分类", origin: .omniFocus, planned: date, remoteID: "privateUnselected"),
            PlanItem(title: "本地内容", planned: date, tags: [a])
        ]
        let filter = PlanFilter(focus: date, source: .omniFocus, selected: [a.id, b.id])
        let result = try report(items, filter)
        let text = result.markdown
        #expect(text.contains(PlanOrigin.omniFocus.label) && text.contains(a.fullName) && text.contains(b.fullName))
        #expect(text.components(separatedBy: "联合验收").count == 2)
        #expect(text.contains("单项验收") && !text.contains("未选分类") && !text.contains("本地内容"))
        #expect(!text.contains("private") && !text.contains(a.id) && !text.contains(b.id))
        #expect(!result.filename.contains("评审"))
    }

    @Test func reviewIncludesOnlyOriginalDatesAndShowsLatestReasonOnlyOnRequest() throws {
        let original = try day(2026, 12, 13), middle = try day(2026, 12, 14), current = try day(2026, 12, 17)
        let moved = PlanItem(title: "跨周交付", planned: current, original: original, moves: [
            .init(from: original, to: middle, reason: "第一次调整", at: original),
            .init(from: middle, to: current, reason: "等待终审", at: middle)
        ])
        let items = [moved, PlanItem(title: "隔日计划", planned: try day(2026, 12, 12)),
                     PlanItem(title: "提前到本日", planned: original, original: current)]
        var filter = PlanFilter(scope: .review, focus: original)
        let week = try report(items, filter)
        #expect(week.title.contains("整周复盘") && week.markdown.contains("隔日计划"))
        #expect(!week.markdown.contains("提前到本日"))
        filter.selectDay(original)
        let daily = try report(items, filter)
        #expect(daily.title.contains("单日复盘") && daily.markdown.contains(moved.title))
        #expect(!daily.markdown.contains("隔日计划") && !daily.markdown.contains("提前到本日"))
        #expect(daily.markdown.contains("2026-12-13") && daily.markdown.contains("2026-12-17"))
        #expect(!daily.markdown.contains("等待终审") && !daily.markdown.contains("第一次调整"))
        let expanded = try report(items, filter, reasons: true)
        #expect(expanded.markdown.contains("等待终审") && !expanded.markdown.contains("第一次调整"))
    }

    @Test func unscheduledUsesThePlanDateAndKeepsExtraOnlyWorkOutOfTheRate() throws {
        let date = try day(2026, 12, 8)
        let inbox = PlanItem(title: "收件任务", status: .done, completed: date, due: date, extra: true)
        let result = try report([inbox, PlanItem(title: "已排期任务", planned: date)],
                                .init(scope: .unscheduled, focus: date))
        #expect(result.title.contains("未排期"))
        #expect(result.markdown.contains(inbox.title) && !result.markdown.contains("已排期任务"))
        #expect(result.markdown.contains("计划完成率 —") && !result.markdown.contains("## 计划内任务"))
    }

    @Test func taskAndFilterMarkupStayInertAndPrivateSourceDetailsStayLocal() throws {
        let date = try day(2026, 12, 8), before = try day(2026, 12, 7)
        let key = EntryKey(library: UUID(), document: UUID())
        let project = PlanFacet(id: "privateProject", path: ["交付", "[方案](https://example.org)"])
        let ref = PlanMarkdown(line: 1, text: "保密原文", heading: "保密章节")
        let clip = Clipping(id: UUID(), key: key, sourceID: nil, documentTitle: "保密文档", libraryName: "保密库",
                            sourceName: nil, locator: nil, quote: "保密选区", note: "保密批注", offset: .zero,
                            created: before, modified: date)
        let items = [
            PlanItem(title: "重点 ![图](https://example.org)", origin: .markdown, status: .done, planned: date, original: before,
                     key: key, project: project, markdown: ref, note: "保密备注",
                     moves: [.init(from: before, to: date, reason: "等待 <b>确认</b>", at: before)]),
            PlanItem(title: "另一个项目", planned: date),
            PlanItem(title: "完成校对", planned: date, key: key, project: project, anchor: clip)
        ]
        let filter = PlanFilter(focus: date, selected: [project.id])
        let result = try report(items, filter, group: .project, reasons: true)
        let text = result.markdown
        #expect(text.contains("时间未知 1 项") && text.contains("完成时间未知"))
        for visible in ["重点", "完成校对", "确认", "方案"] { #expect(text.contains(visible)) }
        for hidden in ["保密", "另一个项目", "](", "https://", "<b>", project.id, key.library.uuidString,
                       key.document.uuidString, items[0].id.uuidString, clip.id.uuidString] {
            #expect(!text.contains(hidden))
        }
        #expect(result.filename.rangeOfCharacter(from: CharacterSet(charactersIn: "/:.")) == nil)
    }

    @Test func reportUsesAllRowsBeyondCalendarPreviewButNeverSilentlyTruncates() throws {
        let date = try day(2026, 12, 8)
        let filter = PlanFilter(focus: date)
        let tasks = (0...PlanCalendarLayout.weekPreview).map { PlanItem(title: "排查第\($0)项", planned: date) }
        let text = try report(tasks, filter).markdown
        for task in tasks { #expect(text.contains(task.title)) }
        let title = String(repeating: "字", count: PlanPolicy.maxTitle)
        let oversized = (0...(Policy.maxNote / PlanPolicy.maxTitle)).map { _ in PlanItem(title: title, planned: date) }
        #expect(throws: Problem.self) { try report(oversized, filter) }
    }

    @Test func emptyInvalidAndDuplicateRowsNeverProducePartialReports() throws {
        let date = try day(2026, 12, 8)
        let filter = PlanFilter(focus: date)
        let valid = PlanItem(title: "处理事项", planned: date)
        let missing = PlanItem(title: "已失联", origin: .omniFocus, planned: date, remoteID: "missing", missing: true)
        let invalid = ["", "任务\n# 新标题", String(repeating: "x", count: PlanPolicy.maxTitle + 1)]
        for title in invalid {
            let malformed = PlanItem(title: title, planned: date)
            #expect(throws: Problem.self) { try report([valid, malformed], filter) }
        }
        for items in [[], [missing], [valid, valid]] {
            #expect(throws: Problem.self) { try report(items, filter) }
        }
    }

    @Test func changedFiltersCannotExportAnEarlierUnfilteredPage() throws {
        let date = try day(2026, 12, 8)
        let page = try PlanProjection.make(items: [PlanItem(title: "范围外", planned: date)],
                                           preferences: .init(), filter: .init(focus: date))
        let stale: [PlanFilter] = [
            .init(focus: date, selected: ["gone"]), .init(focus: date, source: .omniFocus),
            .init(focus: try day(2026, 12, 15)), .init(focus: Date(timeIntervalSince1970: .nan))
        ]
        for filter in stale {
            #expect(throws: Problem.self) { try PlanReport.make(page: page, filter: filter, group: .tag) }
        }
    }

    @Test func cancellationStopsBeforePublishingContent() async throws {
        let date = try day(2026, 12, 8)
        let filter = PlanFilter(focus: date)
        let page = try PlanProjection.make(items: [PlanItem(title: "取消生成", planned: date)],
                                           preferences: .init(), filter: filter)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try PlanReport.make(page: page, filter: filter, group: .tag)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
