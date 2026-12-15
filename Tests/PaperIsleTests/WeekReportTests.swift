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

    @Test("写作素材默认只含跨年周统计，三个勾选项独立控制快照、复盘与实时排期")
    func writingScope() throws {
        let monday = try day(), sunday = try day(Sample.last), next = try day(Sample.next)
        let previousDay = try day(-Sample.next)
        let earlier = PlanItem(title: "保密上周任务", status: .done, planned: previousDay, completed: previousDay)
        let previous = try snapshot([earlier], offset: -Sample.next, notes: Sample.previous)
        let key = EntryKey(library: UUID(), document: UUID())
        let project = PlanFacet(id: "privateID", path: ["保密客户", "文案校对"])
        let tag = PlanFacet(id: "privateTag", path: ["保密标签"])
        let source = PlanMarkdown(line: 1, text: "保密原文", heading: "保密小节")
        let item = PlanItem(title: "正文核对", origin: .markdown, status: .done, planned: monday, completed: sunday,
                            key: key, libraryName: "保密文档库", project: project, tags: [tag], markdown: source, note: "保密备注")
        let rows = [item, PlanItem(title: "未开始事项", planned: sunday),
                    PlanItem(title: "临时支援", status: .done, planned: sunday, completed: sunday, extra: true),
                    PlanItem(title: "已撤销事项", status: .cancelled, planned: monday)]
        let week = try snapshot(rows, notes: Sample.notes)
        let future = PlanItem(title: "下周排版", origin: .omniFocus, planned: next, original: monday,
                              project: PlanFacet(id: "privateLive", path: ["保密实时项目"]), tags: [tag],
                              remoteID: "privateRemote", moves: [.init(from: monday, to: next, reason: "保密原因", at: monday)])
        let input = WeekReportInput(week: week, previous: previous, items: [future])
        let preview = try input.make(options: .init())
        let comparison = try #require(preview.body.split(whereSeparator: \.isNewline).first { $0.hasPrefix("上周快照") })
        for notes in [false, true] {
            for details in [false, true] {
                for following in [false, true] {
                    let options = WeekReportOptions(includeNotes: notes, includeDetails: details, includeNextWeek: following)
                    let text = try input.writingMaterial(options: options)
                    try AppleWritingPolicy.validateInput(text)
                    #expect(text.split(whereSeparator: \.isNewline).contains(comparison))
                    for value in [Sample.monday, Sample.sunday, "计划内完成 1/2", "计划完成率 50%", "临时完成 1/1",
                                  "未完成 1", "延期 1", "已取消 1", "上周快照", "100%"] {
                        #expect(text.contains(value))
                    }
                    for field in WeekNotes.Field.allCases {
                        #expect(text.contains(Sample.notes[keyPath: field.key]) == notes)
                        #expect(!text.contains(Sample.previous[keyPath: field.key]))
                    }
                    for value in rows.map(\.title) + [project.name, WeekDelay.late.label, "项目进展"] {
                        #expect(text.contains(value) == details)
                    }
                    #expect(text.contains(future.title) == following)
                    #expect(text.contains(WeekPolicy.key(next)) == following)
                    for hidden in ["保密", "private", item.id.uuidString, future.id.uuidString, key.library.uuidString,
                                   key.document.uuidString, PlanPolicy.separator, "## ", "**", "18:25"] {
                        #expect(!text.contains(hidden))
                    }
                }
            }
        }
    }

    @Test("快照项目按 ID 汇总去重，重名叶子独立编号，取消项不进入进度分母")
    func writingProjects() throws {
        let monday = try day(), next = try day(Sample.next)
        let first = PlanFacet(id: "firstProject", path: ["内部客户甲", "联调"])
        let second = PlanFacet(id: "secondProject", path: ["内部客户乙", "联调"])
        var moved = PlanItem(title: "核对组件", status: .doing, planned: monday, project: second)
        let items = [
            PlanItem(title: "演示", status: .done, planned: monday, completed: monday, project: first),
            moved,
            PlanItem(title: "暂停评估", status: .cancelled, planned: monday, project: first),
            PlanItem(title: "临时协调", status: .done, planned: monday, completed: monday, extra: true, project: first)
        ]
        let week = try snapshot(items)
        moved.planned = next
        moved.title = "现时标题"
        moved.project = .init(id: first.id, path: ["内部现时项目"])
        let input = WeekReportInput(week: week, previous: nil, items: [moved])
        let text = try input.writingMaterial(options: .init(includeDetails: true))
        let lines = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(first.name) }
        try #require(lines.count == 2)
        for value in ["同名项目 1", "计划内完成 1/1", "临时完成 1/1", "已取消 1"] {
            #expect(lines.first?.contains(value) == true)
        }
        for value in ["同名项目 2", "计划内完成 0/1", "未完成 1", "延期 1"] {
            #expect(lines.last?.contains(value) == true)
        }
        for hidden in ["内部", first.id, second.id, moved.title] { #expect(!text.contains(hidden)) }
        #expect(text.contains("核对组件") && text.contains(PlanStatus.doing.label) && text.contains(WeekDelay.overdue.label))
        let combined = try input.writingMaterial(options: Sample.all)
        #expect(combined.contains("核对组件") && combined.contains(moved.title))
        #expect(!combined.contains("内部"))
        let export = try input.make(options: Sample.all)
        #expect(!export.body.contains(first.name) && !export.body.contains("项目进展"))
    }

    @Test("无任务快照需选中实际内容，下周仅限实时未完成排期，按自然日顺序")
    func writingEmptyScope() throws {
        let monday = try day(), next = try day(Sample.next), end = try day(Sample.next + Sample.last)
        let previous = try snapshot([PlanItem(title: "私有上周", planned: try day(-Sample.next))], offset: -Sample.next)
        let week = try snapshot([], notes: Sample.notes)
        let early = PlanItem(title: "周一待办", planned: next)
        let late = PlanItem(title: "周日待办", status: .doing, planned: end, extra: true)
        let hidden = [
            PlanItem(title: "私有本周", planned: monday), PlanItem(title: "私有仅截止", due: next),
            PlanItem(title: "私有下下周", planned: try day(Sample.next + Sample.next)),
            PlanItem(title: "私有已完成", status: .done, planned: next, completed: next),
            PlanItem(title: "私有取消", status: .cancelled, planned: next),
            PlanItem(title: "私有失联", origin: .omniFocus, planned: next, remoteID: "gone", missing: true)
        ]
        let input = WeekReportInput(week: week, previous: previous, items: [late, early] + hidden)
        #expect(throws: Problem.self) { try input.writingMaterial(options: .init()) }
        #expect(throws: Problem.self) { try input.writingMaterial(options: .init(includeDetails: true)) }
        let notes = try input.writingMaterial(options: .init(includeNotes: true))
        #expect(notes.contains(Sample.notes.summary) && !notes.contains(early.title))
        let text = try input.writingMaterial(options: .init(includeNextWeek: true))
        let a = try #require(text.range(of: early.title))
        let b = try #require(text.range(of: late.title))
        #expect(a.upperBound <= b.lowerBound)
        #expect(text.contains(WeekPolicy.key(end)) && !text.contains("私有") && !text.contains(Sample.notes.summary))
        let empty = try WeekReportInput(week: snapshot([]), previous: nil, items: hidden)
        #expect(throws: Problem.self) { try empty.writingMaterial(options: Sample.all) }
        let cancelled = PlanItem(title: "取消项", status: .cancelled, planned: monday)
        let history = try WeekReportInput(week: snapshot([cancelled]), previous: nil, items: [])
        let cancelledOnly = try history.writingMaterial(options: .init())
        #expect(cancelledOnly.contains("已取消 1 项") && !cancelledOnly.contains("0/0") && !cancelledOnly.contains("%"))
    }

    @Test("不读取未选的无效栏或实时数据，超限、过期与取消不返回部分素材")
    func writingFailures() async throws {
        let title = String(repeating: "字", count: PlanPolicy.maxTitle)
        let monday = try day()
        let rows = (0...(AppleWritingPolicy.maxInput / PlanPolicy.maxTitle)).map { _ in PlanItem(title: title, planned: monday) }
        let week = try snapshot(rows, notes: .init(summary: "错误\u{0}文本"))
        let input = WeekReportInput(week: week, previous: nil, items: [rows[0], rows[0]])
        let text = try input.writingMaterial(options: .init())
        #expect(text.contains("0/\(rows.count)") && !text.contains(title))
        #expect(throws: Problem.self) { try input.writingMaterial(options: .init(includeNotes: true)) }
        #expect(throws: Problem.self) { try input.writingMaterial(options: .init(includeDetails: true)) }
        #expect(throws: Problem.self) { try input.writingMaterial(options: .init(includeNextWeek: true)) }
        let invalid = WeekReportInput(week: week, previous: week, items: [])
        #expect(throws: Problem.self) { try invalid.writingMaterial(options: .init()) }
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.writingMaterial(options: .init())
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
