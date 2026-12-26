import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作周报和写作素材")
struct WorkWeekReportTests {
    private enum Sample {
        static let start = "2026-12-28", last = "2027-01-03", following = "2027-01-04"
        static let next = PlanPolicy.weekDays, sunday = next - WeekPolicy.next
        static let title = "工作周报 · " + start + " 至 " + last
        static let parent = OmniCatalog.Folder(id: "topFolder", name: "上级目录", parentID: nil)
        static let client = OmniCatalog.Folder(id: "leafFolder", name: "读书会", parentID: parent.id)
        static let twin = OmniCatalog.Folder(id: "sameFolder", name: client.name, parentID: parent.id)
        static let project = OmniCatalog.Project(id: "projectOne", name: "新书发布", folderID: client.id)
        static let other = OmniCatalog.Project(id: "projectTwo", name: project.name, folderID: twin.id)
        static let root = OmniCatalog.Project(id: "atRoot", name: "公共资料", folderID: nil)
        static let main = PlanFacet(id: project.id, path: [parent.name, client.name, project.name])
        static let second = PlanFacet(id: other.id, path: main.path)
        static let common = PlanFacet(id: root.id, path: [root.name])
        static let tag = PlanFacet(id: "remoteTag", path: ["筛选关键词"])
        static let first = "核对手稿", cross = "确认排版", extra = "临时答疑", team = "整理共享资料"
        static let pending = "准备活动", late = "归还书籍", later = "确认场地"
        static let note = "保密备注", source = "原文不可附加", reason = "内部改期原因"
        static let summary = "完成排版\n确认场地需求"
        static let summaryMarkdown = "完成排版  \n确认场地需求"
        static let invalid = "非法\u{0}内容", blank = "  \n "
        static let long = String(repeating: "字", count: WorkWeekReport.summaryLimit + 1)
        static let full = String(repeating: "题", count: PlanPolicy.maxTitle)
        static let script = "<script>脚本</script>", link = "[外部](https://example.org)"
        static let injection = "# 标题\n- [ ] 勾选\n" + script + "\n" + link
        static let escaped = ["\\# 标题", "\\- \\[ \\] 勾选", "&lt;script&gt;脚本&lt;/script&gt;",
                              "\\[外部\\]\\(https\\://example.org\\)"].joined(separator: "  \n")
        static let markdownLine = 1
        static let counts = ["实际完成 4 项", "涉及 2 个客户", "涉及 3 个项目", "临时完成 1 项",
                             "本周排期 2 项", "跨周完成 1 项", "未排期完成 1 项", "计划内完成 2/3 项", "计划完成率 67%"]
        static let aliases = ["客户 1", "客户 2", "项目 1", "项目 2", "项目 3"]
        static let clientLabels = ["客户 1 · 读书会 · 1 项", "客户 2 · 读书会 · 1 项"]
        static let otherGroup = "其他工作", empty = "实际完成 0 项", plannedOnly = "计划内完成 0/1 项"
        static let repeated = "其中 1 项已在逾期任务中列出", overdue = "逾期任务", upcoming = "下周待办"
    }

    private typealias S = Sample

    private func day(_ offset: Int = .zero) throws -> Date {
        let monday = try WeekPolicy.decode(S.start)
        return try #require(WeekPolicy.calendar.date(byAdding: .day, value: offset, to: monday))
    }

    private func task(_ title: String, planned: Date? = nil, completed: Date? = nil, due: Date? = nil,
                      extra: Bool = false, project: PlanFacet? = S.main) -> PlanItem {
        PlanItem(title: title, origin: .omniFocus, status: completed == nil ? .todo : .done,
                 planned: planned, completed: completed, due: due, extra: extra, project: project,
                 tags: [S.tag], remoteID: UUID().uuidString, note: S.note)
    }

    private func report(_ items: [PlanItem], filter: OmniTodayIndex.Filter = .init(),
                        folders: Set<String>? = nil, focusIDs: [UUID] = []) throws -> WorkWeekReport {
        let catalog = OmniCatalog(folders: [S.parent, S.client, S.twin], projects: [S.project, S.other, S.root],
                                  taskIDs: items.compactMap(\.remoteID), parents: [:], tags: [S.tag],
                                  plannedDates: [:], displayOnly: [])
        let week = try WorkWeek.make(items: items, catalog: catalog, filter: filter, start: day(),
                                     now: day(S.next), reportFolders: folders, focusIDs: focusIDs)
        return WorkWeekReport(week: week)
    }

    @Test func periodExportKeepsDirectoryPathsInsideThePicker() throws {
        let now = try day()
        let first = task(S.first, completed: now, extra: true)
        let second = task(S.first, completed: now, project: S.second)
        let pending = task(S.later, due: try day(-1), extra: true)
        let items = [first, second, pending]
        let catalog = OmniCatalog(folders: [S.parent, S.client, S.twin], projects: [S.project, S.other],
                                  taskIDs: items.compactMap(\.remoteID), parents: [:], tags: [S.tag],
                                  plannedDates: [:], displayOnly: [])
        let index = try OmniTodayIndex(catalog: catalog, items: items)
        let start = try ReportPeriod(unit: .month, focus: now, now: now).start
        let single = ReportContext(kind: .month, date: start, filter: .init(folderID: S.client.id))
        let multiple = ReportContext(kind: .month, date: start, filter: .init(), folders: [S.client.id, S.twin.id])
        for scope in [single, multiple] {
            let page = try PeriodPage(index: index, context: scope, now: now)
            let report = try page.report(draft: .init(includeTrend: true), layout: nil)
            #expect(report.markdown.contains(S.client.name))
            #expect(!report.markdown.contains(S.parent.name) && !report.markdown.contains(S.client.id))
            #expect(page.pickerPaths[S.project.id]?.contains(S.parent.name) == true)
            #expect(page.facts.extra == 1)
            let layout = ReportLayout(name: S.later, title: S.later, audience: .team,
                                      blocks: [.init(field: .overdue, heading: "逾期")])
            let limited = try page.report(draft: .init(includeOverdue: true), layout: layout)
            #expect(limited.body.contains(PlanReport.Format.temporary) && !limited.body.contains(PeriodUI.extra))
            #expect(!limited.body.contains(S.parent.name))
            #expect(throws: (any Error).self) {
                try page.report(draft: .init(highlights: [UUID()], includeOverdue: true), layout: layout)
            }
            if scope.folders != nil {
                #expect(page.pickerPaths[S.project.id] != page.pickerPaths[S.other.id])
                #expect(Set(page.trends.map(\.label)).count == 2)
            }
        }
    }

    @Test func hiddenResultsDoNotReserveVisibleNumbers() throws {
        let date = try day()
        let source = try report([task(S.first, completed: date), task(S.later, due: date, project: S.second)])
        let layout = ReportLayout(name: S.later, title: S.later, audience: .team,
                                  blocks: [.init(field: .overdue, heading: "逾期")])
        let text = try source.make(.init(start: date, includeOverdue: true), layout: layout).body
        #expect(text.contains(S.later) && text.contains("客户 1") && text.contains("项目 1"))
        #expect(!text.contains(S.first) && !text.contains("客户 2") && !text.contains("项目 2"))
    }

    @Test func layoutRecalculatesOverlapBeforeRendering() throws {
        let shared = task(S.later, planned: try day(S.next), due: try day())
        let source = try report([shared])
        let options = WorkWeekDraft(start: try day(), includeOverdue: true, includeUpcoming: true)
        let nextOnly = ReportLayout(name: S.later, title: S.later, audience: .team,
                                    blocks: [.init(field: .next, heading: "安排")])
        let report = try source.make(options, layout: nextOnly)
        #expect(report.body.contains(S.later))
        #expect(!report.body.contains(S.start))
        #expect(report.body.contains(S.following))
    }

    private enum Focus {
        static let heading = "本周重点进展"
        static let completed = "本周实际完成"
        static let highlightPrefix = "成果精选 · "
        static let partial = "成果精选 · 列出 1 / 2 项"
        static let none = "成果精选 · 列出 0 / 2 项"
        static let counts = ["实际完成 2 项", "涉及 2 个客户", "涉及 2 个项目", "临时完成 0 项",
                             "本周排期 1 项", "跨周完成 0 项", "未排期完成 1 项",
                             "计划内完成 1/2 项", "计划完成率 50%"]

        static func section(in text: String) -> String? {
            guard let start = text.range(of: heading) else { return nil }
            let rest = text[start.upperBound...]
            let end = rest.range(of: completed)?.lowerBound
                ?? rest.range(of: highlightPrefix)?.lowerBound
                ?? rest.endIndex
            return String(rest[..<end])
        }
    }

    @Test("本周重点精选与未完成开关在 Markdown 和写作素材中保持一致")
    func weeklyFocusSelectionAcrossOutputs() throws {
        let done = task(S.first, planned: try day(), completed: try day())
        let other = task(S.cross, completed: try day(), project: S.second)
        let open = task(S.pending, planned: try day())
        let weekReport = try report([done, other, open], focusIDs: [done.id, other.id, open.id])
        let defaults = WorkWeekDraft(start: try day())
        #expect(!defaults.includeOpenFocus)

        struct Case {
            let highlights: Set<UUID>?
            let includeOpenFocus: Bool
            let focusIncluded: [String]
            let focusExcluded: [String]
            let reportExcluded: [String]
            let heading: String
        }

        let cases = [
            Case(highlights: nil, includeOpenFocus: false,
                 focusIncluded: [done.title, other.title], focusExcluded: [open.title],
                 reportExcluded: [open.title], heading: Focus.completed),
            Case(highlights: nil, includeOpenFocus: true,
                 focusIncluded: [done.title, other.title, open.title], focusExcluded: [],
                 reportExcluded: [], heading: Focus.completed),
            Case(highlights: [done.id], includeOpenFocus: false,
                 focusIncluded: [done.title], focusExcluded: [other.title, open.title],
                 reportExcluded: [other.title, open.title], heading: Focus.partial),
            Case(highlights: [done.id], includeOpenFocus: true,
                 focusIncluded: [done.title, open.title], focusExcluded: [other.title],
                 reportExcluded: [other.title], heading: Focus.partial),
            Case(highlights: [], includeOpenFocus: false,
                 focusIncluded: [], focusExcluded: [done.title, other.title, open.title],
                 reportExcluded: [Focus.heading, done.title, other.title, open.title], heading: Focus.none),
            Case(highlights: [], includeOpenFocus: true,
                 focusIncluded: [open.title], focusExcluded: [done.title, other.title],
                 reportExcluded: [done.title, other.title], heading: Focus.none)
        ]

        for entry in cases {
            var draft = WorkWeekDraft(start: try day())
            draft.highlights = entry.highlights
            draft.includeOpenFocus = entry.includeOpenFocus
            #expect(weekReport.hasContent(draft))
            let outputs = [try weekReport.make(draft).markdown, try weekReport.writingMaterial(draft)]
            for text in outputs {
                #expect(text.contains(entry.heading))
                for count in Focus.counts { #expect(text.contains(count)) }
                for forbidden in entry.reportExcluded { #expect(!text.contains(forbidden)) }
                if entry.focusIncluded.isEmpty {
                    #expect(Focus.section(in: text) == nil)
                } else {
                    let section = try #require(Focus.section(in: text))
                    for expected in entry.focusIncluded { #expect(section.contains(expected)) }
                    for excluded in entry.focusExcluded { #expect(!section.contains(excluded)) }
                }
            }
        }
    }

    @Test("仅包含未完成重点时由 includeOpenFocus 统一控制 hasContent 与空章节")
    func openFocusControlsHasContentAndEmptySection() throws {
        let open = task(S.pending)
        let weekReport = try report([open], focusIDs: [open.id])
        let base = WorkWeekDraft(start: try day())
        for highlights: Set<UUID>? in [nil, []] {
            var hidden = base
            hidden.highlights = highlights
            #expect(!weekReport.hasContent(hidden))
            #expect(throws: Problem.self) { try weekReport.make(hidden) }
            #expect(throws: Problem.self) { try weekReport.writingMaterial(hidden) }

            var shown = hidden
            shown.includeOpenFocus = true
            #expect(weekReport.hasContent(shown))
            for text in [try weekReport.make(shown).markdown, try weekReport.writingMaterial(shown)] {
                #expect(text.contains(Focus.heading))
                #expect(text.contains(open.title))
            }
        }

        var summaryOnly = base
        summaryOnly.summary = S.summary
        #expect(weekReport.hasContent(summaryOnly))
        let markdown = try weekReport.make(summaryOnly).markdown
        let material = try weekReport.writingMaterial(summaryOnly)
        #expect(markdown.contains(S.summaryMarkdown))
        #expect(material.contains(S.summary))
        for text in [markdown, material] {
            #expect(!text.contains(Focus.heading))
            #expect(!text.contains(open.title))
        }
    }

    @Test("周报只给精选的完成项附可用链接，跨任务去重，写作素材永远不带链接")
    func selectedLinks() throws {
        let a = EntryKey(library: UUID(), document: UUID()), b = EntryKey(library: UUID(), document: a.document)
        let monday = try day()
        var first = task(S.first, completed: monday), other = task(S.cross, completed: monday)
        first.key = a
        other.key = b
        try first.appendMaterials([.init(key: b, anchor: nil)])
        var input = try report([first, other])
        input.documents = try [a: .init(title: S.source, url: #require(URL(string: a.link))),
                               b: .init(title: S.note, url: #require(URL(string: b.link)))]
        var draft = WorkWeekDraft(start: monday)
        #expect(try !input.make(draft).body.contains(a.link))
        draft.includeLinks = true
        let body = try input.make(draft).body
        #expect(body.contains(a.link) && body.components(separatedBy: b.link).count == 2)
        let writing = try input.writingMaterial(draft)
        #expect(!writing.contains(a.link) && !writing.contains(S.source) && !writing.contains(S.note))
        draft.highlights = [other.id]
        let subset = try input.make(draft).body
        #expect(!subset.contains(a.link) && subset.contains(b.link))
        for field in [ReportLayout.Field.results, .materials] {
            let layout = ReportLayout(name: "工作", title: "周报", audience: .team,
                                      blocks: [.init(field: field, heading: field.label)])
            let selected = try input.make(draft, layout: layout).body
            #expect(selected.contains(b.link) == (field == .materials))
            #expect(!selected.contains(a.link))
        }
    }

    @Test("只精选部分成果时全周统计不变，客户和项目只计列出的明细，写作和笔记同步")
    func selectedDetails() throws {
        let monday = try day()
        let one = task(S.first, planned: monday, completed: monday)
        let two = task(S.cross, planned: monday, completed: monday)
        let hidden = task(S.extra, completed: try day(S.sunday), extra: true, project: S.common)
        let pending = task(S.pending, planned: monday)
        let input = try report([one, two, hidden, pending])
        var draft = WorkWeekDraft(start: monday, highlights: [one.id])
        let report = try input.make(draft)
        let material = try input.writingMaterial(draft)
        let totals = ["实际完成 3 项", "涉及 1 个客户", "涉及 2 个项目", "临时完成 1 项",
                      "本周排期 2 项", "未排期完成 1 项", "计划内完成 2/3 项", "计划完成率 67%"]
        for text in [report.body, try report.draft().body, material] {
            for token in totals + ["成果精选 · 列出 1 / 3 项", S.first] { #expect(text.contains(token)) }
            for token in [S.cross, S.extra, S.team, S.pending, S.root.name, S.otherGroup, "项目 2 ·"] {
                #expect(!text.contains(token))
            }
        }
        #expect(report.body.contains(S.clientLabels[0]))
        #expect(material.contains("客户 1 · 1 项") && material.contains("项目 1 · 1 项"))
        #expect(!material.contains(S.client.name) && !material.contains(S.project.name))
        draft.includeNames = true
        let named = try input.writingMaterial(draft)
        #expect(named.contains(S.clientLabels[0]) && named.contains(S.project.name) && !named.contains(S.root.name))
        draft.highlights = [one.id, two.id, hidden.id]
        let all = try input.make(draft)
        draft.highlights = nil
        #expect(try input.make(draft).markdown == all.markdown)
    }

    @Test("合并客户精选仅传出可见名称，全部取消保留统计、总结和可选待办")
    func mergedSelectionAndEmptyDetails() throws {
        let monday = try day(), next = try day(S.next)
        let one = task(S.first, planned: monday, completed: monday)
        let two = PlanItem(title: S.cross, status: .done, completed: monday, extra: true, project: S.second)
        let pending = task(S.late, planned: next, due: monday)
        let folders: Set<String> = [S.parent.id, S.twin.id]
        let input = try report([one, two, pending], filter: .init(sources: .all), folders: folders)
        var draft = WorkWeekDraft(start: monday, includeNames: true, summary: S.summary,
                                  reportFolders: folders, highlights: [two.id])
        for text in try [input.make(draft).markdown, input.writingMaterial(draft)] {
            for token in ["实际完成 2 项", "涉及 2 个客户", S.cross, two.origin.label, S.clientLabels[0]] {
                #expect(text.contains(token))
            }
            for token in [S.first, S.late, S.parent.name, S.parent.id, S.client.id, S.twin.id, S.project.id] {
                #expect(!text.contains(token))
            }
        }
        draft.highlights = []
        let bare = try input.make(draft).body, material = try input.writingMaterial(draft)
        #expect(bare.contains(S.summaryMarkdown) && material.contains(S.summary))
        for text in [bare, material] {
            for token in [S.client.name, S.parent.name, S.project.name, S.first, S.cross, S.late] {
                #expect(!text.contains(token))
            }
            #expect(text.contains("实际完成 2 项") && text.contains("列出 0 / 2 项"))
        }
        draft.includeOverdue = true
        draft.includeUpcoming = true
        for text in try [input.make(draft).body, input.writingMaterial(draft)] {
            #expect(text.components(separatedBy: S.late).count == 2 && text.contains(S.repeated))
            #expect(text.contains(S.parent.name) && !text.contains(S.first) && !text.contains(S.cross))
        }
    }

    @Test("成果搜索按路径和标题匹配，批量操作保留搜索范围之外的选择和同名实例")
    func searchingHighlights() throws {
        let monday = try day()
        let one = task(S.first, completed: monday)
        let two = task(S.first, completed: monday, project: S.common)
        let three = task(S.cross, completed: monday)
        let week = try report([one, two, three]).week
        let all = try WorkWeekHighlightResults(week: week, query: PlanReport.Format.space)
        let ids = try all.initial(nil)
        #expect(ids == [one.id, two.id, three.id])
        let title = try WorkWeekHighlightResults(week: week, query: S.first)
        #expect(title.rows.map(\.id) == [one.id, two.id])
        let kept = title.selecting(false, in: ids)
        #expect(kept == [three.id])
        let branch = try WorkWeekHighlightResults(week: week, query: S.parent.name)
        #expect(branch.selecting(true, in: kept) == [one.id, three.id])
        #expect(branch.selecting(false, in: nil) == [two.id])
        let none = try WorkWeekHighlightResults(week: week, query: S.note)
        #expect(none.rows.isEmpty && none.selecting(true, in: kept) == kept)
        #expect(all.selecting(false, in: ids).isEmpty && all.selecting(true, in: []).count == ids.count)
        #expect(throws: Problem.self) { try all.initial([UUID()]) }
        let long = String(repeating: S.first, count: PlannerLayout.filterLimit)
        for query in [S.invalid, S.blank, long] {
            #expect(throws: Problem.self) { try WorkWeekHighlightResults(week: week, query: query) }
        }
    }

    @Test("路径、标题和完成时刻都相同的成果可用目录序号分别查找，序号只出现在选择窗口")
    func disambiguatedHighlights() throws {
        let monday = try day()
        let a = task(S.first, completed: monday), b = task(S.first, completed: monday, project: S.second)
        let folders: Set<String> = [S.client.id, S.twin.id]
        let report = try report([b, a], folders: folders)
        let label = report.week.highlightPath(for: a)
        #expect(label != report.week.highlightPath(for: b))
        #expect(!label.contains(S.main.id) && label.contains(S.main.fullName))
        let result = try WorkWeekHighlightResults(week: report.week, query: label)
        #expect(result.rows.map(\.id) == [a.id])
        let draft = WorkWeekDraft(start: monday, includeNames: true, reportFolders: folders,
                                  highlights: result.selecting(true, in: []))
        for text in try [report.make(draft).body, report.writingMaterial(draft)] {
            #expect(!text.contains(label) && !text.contains(S.parent.name))
            #expect(text.components(separatedBy: S.first).count == 2)
        }
    }

    @Test("超长报告可用精选重新生成，未知任务和错误的客户范围不能退回全部成果")
    func recoverLargeReport() throws {
        let monday = try day()
        let items = (.zero...(Policy.maxNote / PlanPolicy.maxTitle)).map { _ in task(S.full, completed: monday) }
        let input = try report(items)
        var draft = WorkWeekDraft(start: monday)
        #expect(throws: Problem.self) { try input.make(draft) }
        #expect(throws: Problem.self) { try input.writingMaterial(draft) }
        draft.highlights = [try #require(items.first).id]
        #expect(try input.make(draft).body.contains(S.full))
        #expect(try input.writingMaterial(draft).contains(S.full))
        draft.highlights = [UUID()]
        #expect(throws: Problem.self) { try input.make(draft) }
        #expect(throws: Problem.self) { try input.writingMaterial(draft) }
        draft.highlights = []
        draft.reportFolders = [S.client.id]
        #expect(throws: Problem.self) { try input.make(draft) }
        #expect(throws: Problem.self) { try input.writingMaterial(draft) }
    }

    @Test("跨年周按完成时间分组，根项目与收件箱不计入客户数，写作默认使用序号")
    func actualAndScheduledCounts() throws {
        let monday = try day(), sunday = try day(S.sunday)
        let rows = try [
            task(S.first, planned: monday, completed: sunday),
            task(S.cross, planned: day(WeekPolicy.prior), completed: monday, project: S.second),
            task(S.extra, completed: sunday, extra: true, project: nil),
            task(S.team, planned: monday, completed: monday, project: S.common),
            task(S.pending, planned: sunday)
        ]
        let input = try report(rows)
        var draft = WorkWeekDraft(start: monday)
        let original = try input.make(draft)
        let material = try input.writingMaterial(draft)
        #expect(input.customerCount == 2 && input.projectCount == 3 && input.extraCount == 1)
        #expect(original.title == S.title && material.hasPrefix(S.title))
        #expect(try original.draft().body == original.body)
        for visible in S.counts + [S.first, S.cross, S.extra, S.team, S.otherGroup, OmniSyncUI.inbox] {
            #expect(original.body.contains(visible) && material.contains(visible))
        }
        for alias in S.aliases { #expect(material.contains(alias)) }
        for hidden in [S.pending, S.note, S.parent.name, S.project.id, S.tag.name] + rows.compactMap(\.remoteID) {
            #expect(!original.markdown.contains(hidden) && !material.contains(hidden))
        }
        draft.includeNames = true
        let named = try input.writingMaterial(draft)
        for label in S.clientLabels { #expect(original.body.contains(label) && named.contains(label)) }
        for real in [S.client.name, S.project.name, S.root.name] {
            #expect(original.body.contains(real) && !material.contains(real) && named.contains(real))
        }
        #expect(!named.contains(S.parent.name))
        #expect(try input.make(draft).markdown == original.markdown)
    }

    @Test("混合来源逐项标识，勾选名称后仍不提供路径、标识、筛选词、原文或备注")
    func mixedSourcePrivacy() throws {
        let monday = try day(), key = EntryKey(library: UUID(), document: UUID())
        let local = PlanItem(title: S.team, status: .done, planned: monday, completed: monday,
                             project: S.main, tags: [S.tag], note: S.note,
                             moves: [.init(from: nil, to: monday, reason: S.reason, at: monday)])
        let markdown = PlanItem(title: S.cross, origin: .markdown, status: .done, completed: monday, key: key,
                                project: S.main, tags: [S.tag], markdown: .init(line: S.markdownLine, text: S.source, heading: nil))
        let rows = [local, markdown, task(S.first, completed: monday), task(S.pending, completed: monday, project: S.second)]
        let filter = OmniTodayIndex.Filter(query: S.tag.name, folderID: S.client.id, sources: .all)
        let input = try report(rows, filter: filter)
        let draft = WorkWeekDraft(start: monday, includeNames: true, summary: S.summary)
        let output = try input.make(draft)
        let text = try input.writingMaterial(draft)
        for token in PlanOrigin.allCases.map(\.label) + [S.first, S.team, S.cross, S.client.name, S.project.name] {
            #expect(output.body.contains(token) && text.contains(token))
        }
        #expect(text.contains(S.summary) && !text.contains(S.parent.name))
        let hidden = [S.source, S.note, S.reason, S.tag.name, S.tag.id, S.project.id, S.client.id, key.link, S.pending]
        for token in hidden + rows.compactMap(\.remoteID) + rows.map({ $0.id.uuidString }) {
            #expect(!output.markdown.contains(token) && !text.contains(token))
        }
    }

    @Test("逾期和下周待办可单独成报，同时勾选时只列一次，未选内容不影响编号")
    func optionalSectionsDeduplicate() throws {
        let monday = try day(), next = try day(S.next)
        let late = task(S.late, planned: next, due: monday, project: S.second)
        let future = task(S.later, planned: next)
        let input = try report([late, future])
        var draft = WorkWeekDraft(start: monday)
        #expect(!input.hasContent(draft))
        #expect(throws: Problem.self) { try input.make(draft) }
        #expect(throws: Problem.self) { try input.writingMaterial(draft) }
        draft.includeOverdue = true
        #expect(input.hasContent(draft))
        let overdue = try input.writingMaterial(draft)
        #expect(overdue.contains(S.overdue) && overdue.contains(S.late) && !overdue.contains(S.later))
        #expect(!overdue.contains(S.client.name) && !overdue.contains(S.project.name) && !overdue.contains(S.following))
        draft.includeOverdue = false
        draft.includeUpcoming = true
        let upcoming = try input.writingMaterial(draft)
        #expect(upcoming.contains(S.upcoming) && upcoming.contains(S.following))
        #expect(upcoming.contains(S.late) && upcoming.contains(S.later) && !upcoming.contains(S.overdue))
        draft.includeOverdue = true
        let both = try [input.make(draft).body, input.writingMaterial(draft)]
        for result in both {
            #expect(result.contains(S.repeated) && result.contains(S.empty))
            #expect(result.components(separatedBy: S.late).count == 2)
            #expect(result.components(separatedBy: S.later).count == 2)
        }
        draft.includeNames = true
        let named = try input.writingMaterial(draft)
        #expect(named.contains(S.client.name) && named.contains(S.project.name) && !named.contains(S.parent.name))
    }

    @Test("支持只有计划或总结的周报，拒绝空稿、无效字段和跨周套用")
    func contentAndDraftBounds() throws {
        let input = try report([])
        var draft = WorkWeekDraft(start: try day(), summary: S.blank)
        #expect(!input.hasContent(draft))
        let planned = try report([task(S.pending, planned: day())])
        #expect(planned.hasContent(draft))
        #expect(try planned.make(draft).body.contains(S.plannedOnly))
        draft.summary = S.summary
        #expect(input.hasContent(draft))
        #expect(try input.writingMaterial(draft).contains(S.summary))
        draft.start = try day(S.next)
        #expect(!input.hasContent(draft))
        #expect(throws: Problem.self) { try input.make(draft) }
        #expect(throws: Problem.self) { try input.writingMaterial(draft) }
        for value in [S.invalid, S.long] {
            let invalid = WorkWeekDraft(start: try day(), summary: value)
            #expect(throws: Problem.self) { try input.make(invalid) }
            #expect(throws: Problem.self) { try input.writingMaterial(invalid) }
        }
    }

    @Test("任务名和多行总结以文本输出，写作容量与报告容量独立，取消不返回部分结果")
    func escapingAndLimits() async throws {
        let monday = try day()
        let draft = WorkWeekDraft(start: monday, summary: S.injection)
        let input = try report([task(S.link, completed: monday)])
        let original = try input.make(draft)
        #expect(!original.body.contains(S.link) && !original.body.contains(S.script))
        #expect(original.body.contains(S.escaped))
        #expect(try input.writingMaterial(draft).contains(S.injection))
        func many(_ limit: Int) throws -> WorkWeekReport {
            try report((.zero...(limit / PlanPolicy.maxTitle)).map { _ in task(S.full, completed: monday) })
        }
        let medium = try many(AppleWritingPolicy.maxInput)
        #expect(try medium.make(draft).body.count > AppleWritingPolicy.maxInput)
        #expect(throws: Problem.self) { try medium.writingMaterial(draft) }
        let large = try many(Policy.maxNote)
        #expect(throws: Problem.self) { try large.make(draft) }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.writingMaterial(draft)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
