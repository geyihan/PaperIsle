import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct WeekReportTests {
    private enum Sample {
        static let monday = "2026-12-28", sunday = "2027-01-03"
        static let next = PlanPolicy.weekDays, last = next - 1
        static let saved = DateComponents(hour: 18, minute: 25)
        static let notes = WeekNotes(summary: "完成联合验收", problems: "准备时间不足", improvements: "提前预约机房")
        static let previous = WeekNotes(summary: "上周内部总结", problems: "上周问题", improvements: "上周建议")
        static let all = WeekReportOptions(includeNotes: true, includeDetails: true, includeNextWeek: true)
    }

    private func day(_ offset: Int = .zero) throws -> Date {
        let start = try WeekPolicy.decode(Sample.monday)
        return try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start))
    }

    private func snapshot(_ items: [PlanItem], offset: Int = .zero, notes: WeekNotes = .init()) throws -> WeekSnapshot {
        let sunday = try day(offset + Sample.last)
        let saved = try #require(PlanPolicy.calendar.date(byAdding: Sample.saved, to: sunday))
        var value = try WeekSnapshot.capture(items: items, start: day(offset), at: saved)
        value.notes = notes
        return value
    }

    @Test func defaultReportKeepsTheCrossYearPeriodAndComparesOnlySavedStatistics() throws {
        let monday = try day(), sunday = try day(Sample.last), last = try day(-Sample.next)
        let earlier = PlanItem(title: "上周私有事项", status: .done, planned: last, completed: last)
        let previous = try snapshot([earlier], offset: -Sample.next, notes: Sample.previous)
        let items = [
            PlanItem(title: "晚到的交接", status: .done, planned: monday, completed: sunday),
            PlanItem(title: "撤销发布", status: .cancelled, planned: monday),
            PlanItem(title: "等待交付", planned: sunday),
            PlanItem(title: "临时核查", status: .done, planned: sunday, completed: sunday, extra: true)
        ]
        let week = try snapshot(items, notes: Sample.notes)
        let input = WeekReportInput(week: week, previous: previous, items: [])
        let report = try input.make(options: .init())
        #expect(report.title.contains(Sample.monday) && report.title.contains(Sample.sunday))
        #expect(report.filename.rangeOfCharacter(from: CharacterSet(charactersIn: "/:.")) == nil)
        for value in [Sample.sunday + " 18:25", "1/2", "50%", "临时完成 1/1", "未完成 1",
                      "延期 1", "已取消 1", "上周快照", "100%"] {
            #expect(report.body.contains(value))
        }
        for hidden in items.map(\.title) + [earlier.title, Sample.notes.summary] {
            #expect(!report.markdown.contains(hidden))
        }
        let expanded = try input.make(options: Sample.all)
        #expect(expanded.markdown.contains(Sample.notes.summary))
        for value in [earlier.title, Sample.previous.summary, Sample.previous.problems, Sample.previous.improvements] {
            #expect(!expanded.markdown.contains(value))
        }
        for item in items { #expect(expanded.body.components(separatedBy: item.title).count == 2) }
        #expect(expanded.body.contains(WeekDelay.late.label))
    }

    @Test func eachOptionControlsItsOwnContentAndNeverExportsTaskMetadata() throws {
        let start = try day(), next = try day(Sample.next)
        let key = EntryKey(library: UUID(), document: UUID())
        let facet = PlanFacet(id: "privateFacet", path: ["内部项目"])
        let source = PlanMarkdown(line: 1, text: "内部原文", heading: "内部章节")
        let current = PlanItem(title: "本周联调", origin: .markdown, planned: start, key: key,
                               libraryName: "内部资料库", project: facet, tags: [facet], markdown: source, note: "内部备注")
        let future = PlanItem(title: "下周复核", origin: .omniFocus, planned: next, original: start,
                              project: facet, tags: [facet], remoteID: "privateRemote", note: "内部备注",
                              moves: [.init(from: start, to: next, reason: "内部原因", at: start)])
        let week = try snapshot([current], notes: Sample.notes)
        let input = WeekReportInput(week: week, previous: nil, items: [future])
        let flags = [false, true]
        for notes in flags {
            for details in flags {
                for following in flags {
                    let options = WeekReportOptions(includeNotes: notes, includeDetails: details, includeNextWeek: following)
                    let report = try input.make(options: options)
                    let draft = try report.draft()
                    #expect(report.markdown == "# " + draft.title + "\n\n" + draft.body)
                    #expect(draft.sources.isEmpty)
                    for value in [Sample.notes.summary, Sample.notes.problems, Sample.notes.improvements] {
                        #expect(draft.body.contains(value) == notes)
                    }
                    #expect(draft.body.contains(current.title) == details)
                    #expect(draft.body.contains(future.title) == following)
                    for hidden in ["内部", "private", current.id.uuidString, future.id.uuidString,
                                   key.library.uuidString, key.document.uuidString] {
                        #expect(!report.markdown.contains(hidden))
                    }
                }
            }
        }
    }

    @Test func archivedAndRescheduledCopiesOfOneTaskAreIndependent() throws {
        let sunday = try day(Sample.last), next = try day(Sample.next)
        var item = PlanItem(title: "保存时的标题", planned: sunday, original: sunday)
        let week = try snapshot([item])
        let archived = try #require(week.entries.first)
        item.planned = next
        item.status = .doing
        item.title = "改期后的标题"
        item.moves.append(.init(from: sunday, to: next, reason: "保密原因", at: sunday))
        let input = WeekReportInput(week: week, previous: nil, items: [item])
        let savedOnly = try input.make(options: .init(includeDetails: true))
        #expect(savedOnly.body.contains(archived.title) && savedOnly.body.contains(archived.status.label))
        #expect(!savedOnly.body.contains(item.title))
        let both = try input.make(options: Sample.all)
        for name in [archived.title, item.title] { #expect(both.body.components(separatedBy: name).count == 2) }
        #expect(both.body.contains("0/1") && !both.body.contains("保密原因"))
        item.status = .done
        item.completed = next
        let after = try WeekReportInput(week: week, previous: nil, items: [item]).make(options: Sample.all)
        #expect(after.body.contains(archived.title) && !after.body.contains(item.title))
    }

    @Test func nextWeekIncludesOnlyOpenScheduledRowsInCalendarOrder() throws {
        let first = try day(Sample.next), last = try day(Sample.next + Sample.last)
        let early = PlanItem(title: "周一部署", status: .doing, planned: first)
        let late = PlanItem(title: "周日加急", planned: last, extra: true)
        let excluded = [
            PlanItem(title: "此前事项", planned: try day(Sample.last)),
            PlanItem(title: "再下一周", planned: try day(Sample.next + Sample.next)),
            PlanItem(title: "仅有截止时间", due: first),
            PlanItem(title: "已经完成", status: .done, planned: first, completed: last),
            PlanItem(title: "已经撤销", status: .cancelled, planned: last),
            PlanItem(title: "失联事项", origin: .omniFocus, planned: last, remoteID: "gone", missing: true)
        ]
        let input = try WeekReportInput(week: snapshot([]), previous: nil, items: [late, early] + excluded)
        let report = try input.make(options: .init(includeNextWeek: true))
        let a = try #require(report.body.range(of: early.title))
        let b = try #require(report.body.range(of: late.title))
        #expect(a.upperBound <= b.lowerBound)
        #expect(report.body.contains(WeekPolicy.key(first)) && report.body.contains(WeekPolicy.key(last)))
        for item in excluded { #expect(!report.markdown.contains(item.title)) }
    }

    @Test func cancelledOnlyWeekHasHistoryButNoWorkOrRateInReports() throws {
        let monday = try day()
        let planned = PlanItem(title: Sample.notes.summary, status: .cancelled, planned: monday)
        let extra = PlanItem(title: Sample.notes.problems, status: .cancelled, planned: monday, extra: true)
        let input = try WeekReportInput(week: snapshot([planned, extra]), previous: nil, items: [])
        let report = try input.make(options: Sample.all)
        #expect(report.body.contains("计划完成率 " + PlanCalendarLayout.valueMissing))
        #expect(report.body.contains("已取消 2 项") && report.body.contains("暂无临时工作"))
        #expect(report.body.contains("未完成 0 项") && report.body.contains("延期 0 项"))
        #expect(!report.body.contains("%") && !report.body.contains("0/0"))
        #expect(report.body.contains(planned.title) && report.body.contains(extra.title))
    }

    @Test func emptyAndTemporaryOnlyWeeksHaveNoCompletionRate() throws {
        let date = try day()
        let extra = PlanItem(title: "额外值守", status: .done, planned: date, completed: date, extra: true)
        for items in [[], [extra]] {
            let week = try snapshot(items)
            let result = try WeekReportInput(week: week, previous: nil, items: []).make(options: .init())
            #expect(!result.body.contains("0/0") && result.body.contains(PlanCalendarLayout.valueMissing))
            #expect(result.body.contains("暂无计划内任务"))
            #expect(result.body.contains(items.isEmpty ? "暂无临时工作" : "临时完成 1/1"))
            #expect(!result.body.contains("%") && !result.body.contains(extra.title))
        }
    }

    @Test func multilineNotesAndTasksCannotInjectHeadingsLinksOrFencesIntoTheExport() throws {
        let notes = WeekNotes(summary: "第一段\r\n\r\n## 伪造章节\n- [ ] 伪造任务",
                              problems: "~~~\n[[内部引用]]\n~~~", improvements: "<b>处理</b>")
        let item = PlanItem(title: "![示例](https://example.org)", planned: try day())
        let week = try snapshot([item], notes: notes)
        let report = try WeekReportInput(week: week, previous: nil, items: []).make(options: Sample.all)
        for visible in ["第一段", "伪造章节", "伪造任务", "内部引用", "处理", "示例"] {
            #expect(report.body.contains(visible))
        }
        for forbidden in ["\n## 伪造章节", "\n- [ ]", "](", "https://", "<b>"] {
            #expect(!report.markdown.contains(forbidden))
        }
        #expect(WikiLinks.spans(in: report.body).isEmpty)
        let paragraphs = Paragraph.parse(report.markdown)
        #expect(!paragraphs.contains { $0.role == .code || ($0.role == .heading && $0.text.contains("伪造")) })
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: MarkdownExport.filename(report.filename))
        try MarkdownExport.report.write(report.markdown, to: url, excluding: [])
        #expect(try Data(contentsOf: url) == Data(report.markdown.utf8))
    }

    @Test func invalidWeeksAndBrokenLiveInputNeverProduceMisleadingPartialOutput() throws {
        let week = try snapshot([])
        for offset in [Int.zero, Sample.next, -Sample.next - Sample.next] {
            let earlier = try snapshot([], offset: offset)
            let input = WeekReportInput(week: week, previous: earlier, items: [])
            #expect(throws: Problem.self) { try input.make(options: .init()) }
        }
        let date = try day(Sample.next), item = PlanItem(title: "重复事项", planned: date)
        let normal = try WeekReportInput(week: week, previous: nil, items: []).make(options: .init())
        for rows in [[item, item], [PlanItem(title: "", planned: date)], [PlanItem(title: "非法日期", planned: .distantFuture)]] {
            let input = WeekReportInput(week: week, previous: nil, items: rows)
            #expect(try input.make(options: .init()).markdown == normal.markdown)
            #expect(throws: Problem.self) { try input.make(options: .init(includeNextWeek: true)) }
        }
    }

    @Test func invalidHandwrittenTextIsNeverPublishedOrSilentlyTrimmed() throws {
        let date = try day()
        let item = PlanItem(title: "待复查", planned: date)
        for summary in ["异常\u{0}输入", String(repeating: "字", count: PlanPolicy.maxNote + 1)] {
            let week = try snapshot([item], notes: WeekNotes(summary: summary))
            let input = WeekReportInput(week: week, previous: nil, items: [])
            #expect(throws: Problem.self) { try input.make(options: .init(includeNotes: true)) }
        }
    }

    @Test func oversizedDetailsFailWithoutTruncationWhileSummaryRemainsAvailable() throws {
        let title = String(repeating: "字", count: PlanPolicy.maxTitle), date = try day()
        let items = (0...(Policy.maxNote / PlanPolicy.maxTitle)).map { _ in PlanItem(title: title, planned: date) }
        let input = try WeekReportInput(week: snapshot(items), previous: nil, items: [])
        let compact = try input.make(options: .init())
        #expect(compact.body.contains("0/\(items.count)"))
        #expect(throws: Problem.self) { try input.make(options: .init(includeDetails: true)) }
    }

    @Test func cancelledGenerationDoesNotReturnAnExport() async throws {
        let input = try WeekReportInput(week: snapshot([]), previous: nil, items: [])
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.make(options: Sample.all)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
