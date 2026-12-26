import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作日报输出")
struct WorkDayReportTests {
    private typealias Ref = WorkDayReport.DocumentReference
    private enum Sample {
        static let calendar = PlanPolicy.calendar
        static let friday = DateComponents(year: 2026, month: 12, day: 11)
        static let monday = DateComponents(year: 2026, month: 12, day: 14)
        static let date = "2026-12-11", next = "2026-12-14"
        static let hour = 17, early = 9, minute = 5, end = 21
        static let folder = OmniCatalog.Folder(id: "categoryID", name: "读书会", parentID: nil)
        static let project = PlanFacet(id: "projectID", path: [folder.name, "阅读交流"])
        static let twin = PlanFacet(id: "twinID", path: project.path)
        static let tag = PlanFacet(id: "tagID", path: ["筛选用词"])
        static let first = "核对手稿", second = "补充图片", inbox = "清点收件"
        static let later = "准备交流", other = "校对讲稿", excluded = "未选待办"
        static let note = "仅在本机的备注", summary = "初稿核对完成", manual = "送交编辑"
        static let document = "阅读笔记", secret = "不应出现"
        static let badMarkup = "![图](https://example.org)"
        static let long = String(repeating: "字", count: WorkDayReport.summaryLimit + 1)
        static let writing = "手稿已校对，插图已补充。"
        static let blank = " \n", invalid = "未接受\u{0}"
        static let time = "17:05", temporary = "临时"
        static let fullTitle = String(repeating: "题", count: PlanPolicy.maxTitle)
        static let overflowCount = AppleWritingPolicy.maxInput / PlanPolicy.maxTitle + 1
        static let pending = "整理书单", overdue = "归还样书", supplement = "确认场地"
        static let title = "工作日报 · " + date, zero = "实际完成 0 项", actual = "实际完成 3 项"
        static let extra = "临时完成 1 项", deadline = "截止 " + date + " 09:05"
        static let lateHeading = "已逾期 · 1 项", pendingHeading = "当日待办 · 1 项"
        static let nextHeading = "下一工作日计划 · " + next, none = "暂无待办。"
        static let manualLines = manual + "\n  \n " + supplement + "  "
        static let plainTitle = "复核 [配图] & 尺寸"
        static let plainMaterial = [title, "实际完成 1 项", "工作总结", summary, "已完成", plainTitle]
            .joined(separator: PlanReport.Format.newline)
    }

    private typealias S = Sample

    private func date(_ day: DateComponents = S.friday, hour: Int = S.hour) throws -> Date {
        var parts = day
        parts.hour = hour
        parts.minute = S.minute
        return try #require(S.calendar.date(from: parts))
    }

    private func completed(_ title: String = S.first, project: PlanFacet? = S.project,
                           hour: Int = S.hour, extra: Bool = false) throws -> PlanItem {
        PlanItem(title: title, origin: .omniFocus, status: .done, completed: try date(hour: hour),
                 extra: extra, project: project, tags: [S.tag], remoteID: UUID().uuidString, note: S.note)
    }

    private func upcoming(_ title: String = S.later, project: PlanFacet? = S.project) throws -> PlanItem {
        PlanItem(title: title, origin: .omniFocus, planned: try date(S.monday), project: project,
                 tags: [S.tag], remoteID: UUID().uuidString, note: S.note)
    }

    private func workDay(_ items: [PlanItem], filter: OmniTodayIndex.Filter = .init()) throws -> WorkDay {
        let projects = [S.project, S.twin].map { OmniCatalog.Project(id: $0.id, name: $0.name, folderID: S.folder.id) }
        let catalog = OmniCatalog(folders: [S.folder], projects: projects, taskIDs: items.compactMap(\.remoteID),
                                  parents: [:], tags: [S.tag], plannedDates: [:], displayOnly: [])
        return try WorkDay.make(items: items, catalog: catalog, filter: filter, date: date(), now: date(hour: S.end))
    }

    @Test("多份日报资料只输出一次，默认关闭，写作素材排除链接")
    func additionalLinks() throws {
        let a = EntryKey(library: UUID(), document: UUID()), b = EntryKey(library: UUID(), document: a.document)
        var first = try completed(), other = try completed(S.second)
        first.key = a
        try first.appendMaterials([.init(key: b, anchor: nil)])
        try other.appendMaterials([.init(key: b, anchor: nil)])
        let doc = try Ref(title: S.document, url: #require(URL(string: a.link)))
        let extra = try Ref(title: S.secret, url: #require(URL(string: b.link)))
        let report = WorkDayReport(day: try workDay([first, other]), documents: [a: doc, b: extra], summary: "")
        #expect(try !report.make(options: .init()).body.contains(b.link))
        let options = WorkDayOptions(includeLinks: true)
        let body = try report.make(options: options).body
        #expect(body.contains(a.link) && body.components(separatedBy: b.link).count == 2)
        #expect(try !report.writingMaterial(options: options).contains(S.secret))
        let layout = ReportLayout(name: S.document, title: S.document, audience: .team,
                                  blocks: [.init(field: .materials, heading: "资料")])
        let links = try report.make(options: options, layout: layout).body
        #expect(links.contains(a.link) && links.components(separatedBy: b.link).count == 2)
        #expect(!links.contains(S.first) && !links.contains(S.note))
    }

    @Test("整份日报素材沿用可见任务范围、跨周末排期与去重，不包含客户、备注、链接和原文")
    func materialRespectsScopeAndSelection() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let local = PlanItem(title: S.second, status: .done, completed: try date(), extra: true,
                             project: S.project, note: S.note)
        let markdown = PlanItem(title: S.other, origin: .markdown, status: .done, completed: try date(), key: key,
                                project: S.project, markdown: .init(line: 1, text: S.secret, heading: nil))
        let overdue = PlanItem(title: S.overdue, planned: try date(S.monday), due: try date(hour: S.early),
                               project: S.project, note: S.secret)
        let pending = PlanItem(title: S.pending, planned: try date(), project: S.project)
        let excluded = try upcoming(S.excluded)
        let items = try [completed(), local, markdown, overdue, pending, upcoming(), excluded, completed(S.inbox, project: nil)]
        let filter = OmniTodayIndex.Filter(query: S.project.name, folderID: S.folder.id, sources: .all)
        let day = try workDay(items, filter: filter)
        let doc = try Ref(title: S.document, url: #require(URL(string: key.link)))
        let input = WorkDayReport(day: day, documents: [key: doc], summary: S.summary)
        var options = WorkDayOptions(includeLinks: true, includeNotes: true, includePending: true,
                                     includeUpcoming: true, excludedUpcoming: [excluded.id], upcomingNote: S.manualLines)
        let preview = try input.make(options: options)
        let layout = ReportLayout(name: "摘要", title: "日报", audience: .team,
                                  blocks: [.init(field: .summary, heading: "概述")])
        let brief = try input.make(options: options, layout: layout)
        #expect(brief.body.contains(S.summary))
        #expect(!brief.body.contains(S.note) && !brief.body.contains(key.link))
        #expect(!brief.body.contains(S.first) && !brief.body.contains(S.manual))
        let text = try input.writingMaterial(options: options)
        #expect(preview.body.contains(S.note) && preview.body.contains(key.link))
        #expect(text.hasPrefix(S.title))
        for visible in [S.actual, S.extra, S.first, S.second, S.other, S.summary, S.lateHeading, S.overdue, S.deadline,
                        S.pendingHeading, S.pending, S.nextHeading, S.later, S.manual, S.supplement] {
            #expect(preview.body.contains(visible))
            #expect(text.components(separatedBy: visible).count == 2)
        }
        for label in PlanOrigin.allCases.map(\.label) + [S.time] { #expect(text.contains(label)) }
        let hidden = [S.secret, S.note, S.document, key.link, S.excluded, S.inbox, S.folder.name, S.folder.id,
                      S.project.id, S.project.name, S.tag.name, S.tag.id] + items.compactMap(\.remoteID)
        for value in hidden + items.map({ $0.id.uuidString }) { #expect(!text.contains(value)) }
        options.includePending = false
        let upcomingOnly = try input.writingMaterial(options: options)
        #expect(upcomingOnly.contains(S.overdue) && !upcomingOnly.contains(S.pending))
        #expect(!upcomingOnly.contains(S.deadline) && !upcomingOnly.contains(S.lateHeading))
        options.includeUpcoming = false
        let completedOnly = try input.writingMaterial(options: options)
        for hidden in [S.next, S.overdue, S.pending, S.later, S.manual, S.supplement] {
            #expect(!completedOnly.contains(hidden))
        }
    }

    @Test("纯文本素材隐藏项目和关闭的时间、临时标记及未启用的私有调整")
    func materialUsesPlainTitlesAndIgnoresHiddenEdits() throws {
        let task = try completed(S.plainTitle, extra: true)
        let day = try workDay([task, upcoming()])
        let input = WorkDayReport(day: day, documents: [:], summary: S.summary)
        var options = WorkDayOptions(showTime: false, showExtra: false,
                                     excludedUpcoming: [task.id], upcomingNote: S.invalid)
        #expect(try input.writingMaterial(options: options) == S.plainMaterial)
        options.groupByProject = false
        #expect(try input.writingMaterial(options: options) == S.plainMaterial)
        options.includePending = true
        #expect(throws: Problem.self) { try input.writingMaterial(options: options) }
        options.includePending = false
        options.includeUpcoming = true
        #expect(throws: Problem.self) { try input.writingMaterial(options: options) }
        options.upcomingNote = ""
        #expect(throws: Problem.self) { try input.writingMaterial(options: options) }
        options.excludedUpcoming = Set(day.upcoming.map(\.id))
        let none = try input.writingMaterial(options: options)
        #expect(none.contains(S.nextHeading) && none.contains(S.none) && !none.contains(S.later))
    }

    @Test("日报素材沿用空日报限制，拒绝非法、超长和超出写作容量的输入")
    func materialRejectsInvalidAndOversizedInput() throws {
        let day = try workDay([upcoming()])
        let options = WorkDayOptions(includeUpcoming: true, upcomingNote: S.manual)
        for invalid in [S.blank, S.long, S.invalid] {
            let input = WorkDayReport(day: day, documents: [:], summary: invalid)
            #expect(throws: Problem.self) { try input.writingMaterial(options: options) }
        }
        let manual = WorkDayReport(day: day, documents: [:], summary: S.summary)
        let text = try manual.writingMaterial(options: options)
        #expect(text.contains(S.zero) && text.contains(S.summary) && text.contains(S.later))
        let tasks = try (.zero..<S.overflowCount).map { _ in try completed(S.fullTitle) }
        let large = try WorkDayReport(day: workDay(tasks), documents: [:], summary: S.summary)
        #expect(try large.make(options: .init()).body.count > AppleWritingPolicy.maxInput)
        #expect(throws: Problem.self) { try large.writingMaterial(options: .init()) }
    }

    @Test("写作工具只接收选中的总结或已完成明细，混合来源必须先核对当前预览")
    func writingUsesOnlyApprovedFields() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let local = PlanItem(title: S.second, status: .done, completed: try date(), extra: true,
                             key: key, project: S.project, note: S.note)
        let rows = try [local, completed(), upcoming(), completed(S.excluded, project: nil)]
        let day = try workDay(rows, filter: .init(folderID: S.folder.id, sources: .all))
        let page = try WorkDayPage(day: day, shelves: [], version: UUID())
        let options = WorkDayOptions(includeLinks: true, includeNotes: true, includePending: true,
                                     includeUpcoming: true, upcomingNote: S.manual)
        let draft = WorkDayDraft(date: day.date, options: options, summary: S.summary)
        let preview = UUID()
        var consent = CustomerReportConsent()
        func prepare(_ mode: WorkDayWriting.Mode) throws -> WorkDayWriting {
            try WorkDayWriting(mode: mode, draft: draft, page: page, preview: preview, consent: consent)
        }
        #expect(throws: Problem.self) { try prepare(.details) }
        #expect(throws: Problem.self) { try prepare(.summary) }
        consent.set(true, for: preview)
        let summary = try prepare(.summary), details = try prepare(.details)
        #expect(summary.text == S.summary)
        for visible in [S.first, S.second, S.time, S.temporary, PlanOrigin.local.label, PlanOrigin.omniFocus.label] {
            #expect(details.text.contains(visible))
        }
        for privateValue in [S.summary, S.note, S.later, S.manual, S.excluded, S.folder.name, S.project.name,
                             S.project.id, S.tag.name, key.link] + rows.compactMap(\.remoteID) {
            #expect(!details.text.contains(privateValue))
        }
        let next = try details.applying(S.writing, draft: draft, page: page, preview: preview, consent: consent)
        #expect(next.summary == S.writing && next.options == options && next.date == day.date)
        #expect(next.needsConfirmation(saved: draft.exportedEdits))
        #expect(!details.matches(draft: next, preview: preview, consent: consent))
        #expect(!details.matches(draft: draft, preview: UUID(), consent: consent))
        #expect(!details.matches(draft: draft, preview: nil, consent: consent))
        #expect(!consent.allows(.all, preview: UUID()))
        let original = try page.report(for: draft), updated = try page.report(for: next)
        #expect(updated.body == original.body.replacingOccurrences(of: S.summary, with: S.writing))
        consent.set(false, for: preview)
        #expect(throws: Problem.self) {
            try details.applying(S.writing, draft: draft, page: page, preview: preview, consent: consent)
        }
    }

    @Test("写作明细随可见标记变化，空输入、超长、原样写回和失效页面均被拒绝")
    func writingRejectsUnsafeChanges() throws {
        let day = try workDay([completed(extra: true)])
        let page = try WorkDayPage(day: day, shelves: [], version: UUID())
        let draft = WorkDayDraft(date: day.date, options: .init(showTime: false, showExtra: false))
        let preview = UUID(), consent = CustomerReportConsent()
        func prepare(_ mode: WorkDayWriting.Mode, _ page: WorkDayPage) throws -> WorkDayWriting {
            try WorkDayWriting(mode: mode, draft: draft, page: page, preview: preview, consent: consent)
        }
        #expect(throws: Problem.self) { try prepare(.summary, page) }
        let details = try prepare(.details, page)
        #expect(details.text.contains(S.first) && !details.text.contains(S.time) && !details.text.contains(S.temporary))
        for invalid in [S.long, S.invalid, S.blank, details.text] {
            #expect(throws: Problem.self) {
                try details.applying(invalid, draft: draft, page: page, preview: preview, consent: consent)
            }
        }
        var changed = draft
        changed.options.includeNotes.toggle()
        #expect(throws: Problem.self) {
            try details.applying(S.writing, draft: changed, page: page, preview: preview, consent: consent)
        }
        let replaced = try WorkDayPage(day: day, shelves: [], version: UUID())
        #expect(throws: Problem.self) {
            try details.applying(S.writing, draft: draft, page: replaced, preview: preview, consent: consent)
        }
        let many = try (.zero..<S.overflowCount).map { _ in try completed(S.fullTitle) }
        for rows in [many, []] {
            let other = try WorkDayPage(day: workDay(rows), shelves: [], version: UUID())
            #expect(throws: Problem.self) { try prepare(.details, other) }
        }
    }

    @Test("混合日报标记来源，按当前目录合并改名项目，去重待办并排除无关资料")
    func mixedCustomerReportPreservesPrivacyAndIdentity() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        let prior = PlanFacet(id: S.project.id, path: ["旧路径"])
        let unrelated = PlanFacet(id: "other", path: S.project.path)
        let local = PlanItem(title: S.second, status: .done, completed: try date(), project: prior, note: S.note)
        let markdown = PlanItem(title: S.other, origin: .markdown, status: .done, completed: try date(),
                                key: key, project: prior, markdown: .init(line: 1, text: S.secret, heading: nil))
        let late = PlanItem(title: S.later, planned: try date(S.monday), due: try date(hour: S.early),
                            project: prior, note: S.secret)
        let rows = try [completed(), local, markdown, late,
                        PlanItem(title: S.excluded, status: .done, completed: date(), project: unrelated)]
        let doc = try Ref(title: S.document, url: #require(URL(string: key.link)))
        let normal = try workDay(rows, filter: .init(folderID: S.folder.id))
        let day = try workDay(rows, filter: .init(folderID: S.folder.id, sources: .all))
        #expect(normal.completed.map(\.title) == [S.first] && normal.upcoming.isEmpty)
        #expect(day.completed.count == 3 && day.overlappingUpcoming == [late.id])
        #expect(day.completed.allSatisfy { $0.project == S.project })
        let input = WorkDayReport(day: day, documents: [key: doc], summary: "")
        let preview = try input.make(options: .init(includePending: true, includeUpcoming: true))
        for value in [CustomerSources.all.label, S.first, S.second, S.other, S.later,
                      "实际完成 3 项", "涉及 1 个项目", PlanOrigin.omniFocus.label, PlanOrigin.markdown.label] {
            #expect(preview.body.components(separatedBy: value).count == 2)
        }
        #expect(preview.body.components(separatedBy: S.project.fullName).count == 3)
        #expect(preview.markdown.contains(PlanOrigin.local.label))
        for value in [S.note, S.secret, S.excluded, prior.name, S.document, key.link, S.project.id] {
            #expect(!preview.markdown.contains(value))
        }
        let detailed = try input.make(options: .init(groupByProject: false, includeLinks: true, includeNotes: true))
        #expect(detailed.body.contains(S.note) && detailed.body.contains(key.link) && detailed.body.contains(S.document))
        #expect(!detailed.body.contains(S.secret) && !detailed.body.contains(prior.name))
        #expect(throws: Problem.self) { try workDay(rows, filter: .init(sources: .all)) }
    }

    @Test func totalsCountActualCompletionsAndDistinctProjectIdentitiesWithInboxSeparate() throws {
        let rows = try [completed(), completed(S.second, project: S.twin, extra: true),
                        completed(S.inbox, project: nil), completed(S.other, hour: S.early), upcoming()]
        let input = try WorkDayReport(day: workDay(rows), documents: [:], summary: S.summary)
        let report = try input.make(options: .init())
        let draft = try report.draft()
        #expect(report.title == "工作日报 · " + S.date)
        #expect(report.markdown == "# " + draft.title + "\n\n" + draft.body)
        #expect(draft.sources.isEmpty && draft.body == report.body)
        for value in ["实际完成 4 项", "涉及 2 个项目", "收件箱 1 项", "临时完成 1 项", "17:05", "09:05",
                      "### 收件箱", S.project.fullName + "（同名项目 1）", S.project.fullName + "（同名项目 2）", S.summary] {
            #expect(report.body.contains(value))
        }
        for item in rows where item.status == .done { #expect(report.body.components(separatedBy: item.title).count == 2) }
        for value in [S.later, S.next, S.note, S.tag.name, S.project.id, S.twin.id, S.tag.id, "完成率", "%"] {
            #expect(!report.markdown.contains(value))
        }
    }

    @Test func ungroupedOutputKeepsTimeOrderAndSwitchesNeverRemoveCompletedWork() throws {
        let rows = try [completed(S.first, hour: S.early, extra: true), completed(S.inbox, project: nil)]
        let report = try WorkDayReport(day: workDay(rows), documents: [:], summary: "")
            .make(options: .init(groupByProject: false, showTime: false, showExtra: false))
        for hidden in ["### ", "临时", "工作总结", "17:05", "09:05"] { #expect(!report.body.contains(hidden)) }
        let first = try #require(report.body.range(of: S.inbox))
        let last = try #require(report.body.range(of: S.first))
        #expect(first.upperBound < last.lowerBound)
        #expect(report.body.contains("实际完成 2 项"))
    }

    @Test func filterNeverWidensAndSearchTermsDoNotAppearInScopeOrFilename() throws {
        let filter = OmniTodayIndex.Filter(query: S.tag.name, project: .project(S.project.id))
        let rows = try [completed(), completed(S.second, project: S.twin), upcoming(), upcoming(S.excluded, project: nil)]
        let day = try workDay(rows, filter: filter)
        let report = try WorkDayReport(day: day, documents: [:], summary: "").make(options: .init(includeUpcoming: true))
        for included in [S.first, S.later, S.project.fullName, "关键词筛选"] { #expect(report.body.contains(included)) }
        for value in [S.second, S.excluded, S.tag.name, S.tag.id, S.project.id] + rows.compactMap(\.remoteID) {
            #expect(!report.markdown.contains(value))
        }
        let empty = try workDay(rows, filter: .init(query: S.secret))
        #expect(throws: Problem.self) {
            try WorkDayReport(day: empty, documents: [:], summary: "").make(options: .init(includeUpcoming: true))
        }
        let summary = try WorkDayReport(day: empty, documents: [:], summary: S.summary).make(options: .init(includeUpcoming: true))
        for hidden in [S.secret, S.first, S.second, S.later, S.excluded] { #expect(!summary.body.contains(hidden)) }
        #expect(throws: Problem.self) {
            try workDay(rows, filter: .init(project: .project(S.secret)))
        }
    }

    @Test func unfinishedWorkCanBecomeANoteWithAnExplicitZeroAndNoEmptySection() throws {
        var today = try upcoming(S.first)
        today.planned = try date()
        let day = try workDay([today, upcoming()])
        let input = WorkDayReport(day: day, documents: [:], summary: S.summary)
        let draft = try input.make(options: .init()).draft()
        for visible in ["实际完成 0 项", "涉及 0 个项目", "## 工作总结", S.summary] { #expect(draft.body.contains(visible)) }
        for hidden in ["## 已完成", S.first, S.later, S.note] { #expect(!draft.body.contains(hidden)) }
        let report = try input.make(options: .init(includeUpcoming: true, upcomingNote: S.manual + "\n" + S.other))
        #expect(report.body.contains(S.later) && report.body.contains("- " + S.manual + "\n- " + S.other))
        #expect(!report.body.contains("## 已完成") && !report.body.contains(S.first))
        let page = try WorkDayPage(day: day, shelves: [], version: UUID())
        let manual = WorkDayDraft(date: day.date, summary: S.summary)
        let preview = UUID(), consent = CustomerReportConsent()
        let writing = try WorkDayWriting(mode: .summary, draft: manual, page: page, preview: preview, consent: consent)
        #expect(writing.text == S.summary)
        let next = try writing.applying(S.writing, draft: manual, page: page, preview: preview, consent: consent)
        #expect(next.summary == S.writing && day.completed.isEmpty)
        #expect(throws: Problem.self) {
            try WorkDayWriting(mode: .details, draft: manual, page: page, preview: preview, consent: consent)
        }
    }

    @Test func upcomingPlansAloneCannotSubstituteForAWorkSummary() throws {
        let day = try workDay([upcoming()])
        let options = WorkDayOptions(includeUpcoming: true, upcomingNote: S.manual)
        for blank in ["", " \n  "] {
            let input = WorkDayReport(day: day, documents: [:], summary: blank)
            #expect(throws: Problem.self) { try input.make(options: options) }
        }
    }

    @Test func nextWorkdaySelectionAndHandwrittenChangesStayOutOfTheStoredSchedule() throws {
        let removed = try upcoming(S.excluded, project: S.twin)
        let day = try workDay([completed(), removed, upcoming()])
        let original = day.upcoming
        let input = WorkDayReport(day: day, documents: [:], summary: "")
        var options = WorkDayOptions(includeUpcoming: true, excludedUpcoming: [removed.id], upcomingNote: S.manual)
        let report = try input.make(options: options)
        for token in ["下一工作日计划 · " + S.next, S.manual, S.later] { #expect(report.body.contains(token)) }
        #expect(!report.body.contains(S.excluded) && !report.body.contains("同名项目"))
        options.excludedUpcoming = Set(original.map(\.id))
        options.upcomingNote = ""
        let none = try input.make(options: options)
        #expect(none.body.contains("暂无待办") && !none.body.contains(S.excluded) && !none.body.contains(S.later))
        #expect(input.day.upcoming == original)
        let restored = try input.make(options: .init(includeUpcoming: true))
        #expect(restored.body.contains(S.excluded) && restored.body.contains(S.later) && !restored.body.contains(S.manual))
    }

    @Test func unknownExclusionsFailAndHiddenNextWorkdayIgnoresPrivateEdits() throws {
        let done = try completed()
        let input = try WorkDayReport(day: workDay([done, upcoming()]), documents: [:], summary: "")
        var options = WorkDayOptions(includeUpcoming: true, excludedUpcoming: [done.id], upcomingNote: S.manual)
        #expect(throws: Problem.self) { try input.make(options: options) }
        options.includeUpcoming = false
        let hidden = try input.make(options: options)
        for value in [S.manual, S.later, S.next] { #expect(!hidden.markdown.contains(value)) }
        options.excludedUpcoming = []
        options.upcomingNote = S.long
        #expect(try input.make(options: options).body == hidden.body)
        options.includeUpcoming = true
        #expect(throws: Problem.self) { try input.make(options: options) }
    }

    @Test func onlyExplicitNotesAndCanonicalDocumentLinksCanAppearInADraft() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        var linked = try completed()
        linked.key = key
        linked.anchor = Clipping(id: UUID(), key: key, sourceID: UUID(), documentTitle: S.secret, libraryName: S.secret,
                                 sourceName: S.secret, locator: S.secret, quote: S.secret, note: S.secret,
                                 offset: .zero, created: try date(), modified: try date())
        let day = try workDay([linked])
        let url = try #require(URL(string: key.link))
        let input = WorkDayReport(day: day, documents: [key: .init(title: S.document, url: url)], summary: "")
        let remoteID = try #require(linked.remoteID)
        for field in [ReportLayout.Field.results, .materials] {
            let layout = ReportLayout(name: "工作", title: "日报", audience: .team,
                                      blocks: [.init(field: field, heading: field.label)])
            let selected = try input.make(options: .init(includeLinks: true), layout: layout)
            #expect(selected.body.contains(key.link) == (field == .materials))
            #expect(selected.body.contains(linked.title) == (field == .results))
        }
        for links in [true, false] {
            for notes in [true, false] {
                let report = try input.make(options: .init(includeLinks: links, includeNotes: notes))
                #expect(report.body.contains(S.note) == notes)
                #expect(report.body.contains(S.document) == links && report.body.contains(key.link) == links)
                for value in [S.secret, remoteID, linked.id.uuidString] { #expect(!report.body.contains(value)) }
                let references = Paragraph.parse(try report.draft().body).compactMap { ClippingMarkdown.reference(in: $0.text)?.key }
                #expect(references == (links ? [key] : []))
            }
        }
        let gone = WorkDayReport(day: day, documents: [:], summary: "")
        let result = try gone.make(options: .init(includeLinks: true))
        #expect(!result.body.contains(key.link) && !result.body.contains(S.secret))
    }

    @Test func malformedOrMismatchedReferencesCannotCreateLocalOrExternalLinks() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        var row = try completed()
        row.key = key
        let day = try workDay([row])
        let other = EntryKey(library: UUID(), document: key.document)
        for raw in ["file:///tmp/example.md", "https://example.org", other.link, key.link + "?extra", key.link + "#extra",
                    key.link + "/", key.link.lowercased().replacingOccurrences(of: "document", with: "task")] {
            let url = try #require(URL(string: raw))
            let input = WorkDayReport(day: day, documents: [key: Ref(title: S.document, url: url)], summary: "")
            #expect(throws: Problem.self) { try input.make(options: .init(includeLinks: true)) }
            #expect(try !input.make(options: .init()).body.contains(S.document))
        }
        let url = try #require(URL(string: key.link))
        for title in ["", "标题\n新行", String(repeating: "字", count: Policy.maxName + 1)] {
            let input = WorkDayReport(day: day, documents: [key: Ref(title: title, url: url)], summary: "")
            #expect(throws: Problem.self) { try input.make(options: .init(includeLinks: true)) }
        }
    }

    @Test func nextWorkdayNeverIncludesTaskNotesOrLinksEvenForTheSameDocument() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        var finished = try completed()
        finished.key = key
        var future = try upcoming()
        future.key = key
        future.note = S.secret
        future.extra = true
        let document = try Ref(title: S.document, url: #require(URL(string: key.link)))
        let input = try WorkDayReport(day: workDay([finished, future]), documents: [key: document], summary: "")
        let options = WorkDayOptions(includeLinks: true, includeNotes: true, includeUpcoming: true)
        let report = try input.make(options: options)
        let sections = report.body.components(separatedBy: "## 下一工作日计划")
        try #require(sections.count == 2)
        #expect(sections[0].contains(key.link) && sections[0].contains(S.note))
        #expect(sections[1].contains(S.later) && sections[1].contains(S.project.fullName) && sections[1].contains("临时"))
        #expect(!sections[1].contains(key.link) && !sections[1].contains(S.document) && !report.body.contains(S.secret))
    }

    @Test func folderReportIncludesOptionalPendingWorkOnlyOnceAndKeepsPrivateDataOut() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        var finished = try completed()
        finished.key = key
        var overdue = try upcoming(S.other, project: S.twin)
        overdue.key = key
        overdue.note = S.secret
        overdue.due = try date(hour: S.early)
        var pending = try upcoming(S.second)
        pending.planned = try date()
        pending.note = S.secret
        let items = try [finished, overdue, pending, upcoming(), completed(S.inbox, project: nil)]
        let day = try workDay(items, filter: .init(folderID: S.folder.id))
        let document = try Ref(title: S.document, url: #require(URL(string: key.link)))
        let input = WorkDayReport(day: day, documents: [key: document], summary: "")
        let base = try input.make(options: .init())
        #expect(base.body.contains("文件夹 " + S.folder.name))
        for value in [S.other, S.second, S.later, S.secret, S.inbox, S.folder.id, "同名项目", "已逾期", "当日待办"] {
            #expect(!base.markdown.contains(value))
        }
        let options = WorkDayOptions(includeLinks: true, includeNotes: true, includePending: true, includeUpcoming: true)
        let report = try input.make(options: options)
        for value in [S.first, S.second, S.later, S.other, S.note, S.document, key.link] {
            #expect(report.body.components(separatedBy: value).count == 2)
        }
        for hidden in [S.secret, S.inbox, S.folder.id, S.project.id, S.twin.id] + items.compactMap(\.remoteID) {
            #expect(!report.markdown.contains(hidden))
        }
        for visible in ["实际完成 1 项", "涉及 1 个项目", "## 已逾期 · 1 项", "## 当日待办 · 1 项",
                        "截止 " + S.date + " 09:05", "已在上方列出", "## 下一工作日计划"] {
            #expect(report.body.contains(visible))
        }
        let normal = try input.make(options: .init(includeUpcoming: true))
        #expect(normal.body.contains(S.other) && !normal.body.contains(S.second) && !normal.body.contains("已逾期"))
        let noFolder = try WorkDayReport(day: workDay(items), documents: [:], summary: "")
        #expect(throws: Problem.self) { try noFolder.make(options: options) }
    }

    @Test func multilineFieldsDoNotInjectLinksHeadingsOrTasks() throws {
        let key = EntryKey(library: UUID(), document: UUID())
        var row = try completed(S.badMarkup)
        row.key = key
        row.note = "## 伪造小节\n- [ ] 自建任务\n~~~"
        let reference = try Ref(title: S.badMarkup, url: #require(URL(string: key.link)))
        let summary = "<b>标题</b>\r\n\r\n# 伪造标题\n[[引用]]"
        let input = try WorkDayReport(day: workDay([row]), documents: [key: reference], summary: summary)
        let options = WorkDayOptions(includeLinks: true, includeNotes: true, includeUpcoming: true,
                                     upcomingNote: S.badMarkup + "\n- [ ] 假待办")
        let report = try input.make(options: options)
        for value in ["<b>", "\n# 伪造标题", "## 伪造小节", "- [ ]", "[[引用]]", "~~~", "https://"] {
            #expect(!report.markdown.contains(value))
        }
        #expect(report.markdown.components(separatedBy: "](").count == 2)
        #expect(report.markdown.contains(key.link))
    }

    @Test func oversizedFieldsAndReportsFailWithoutPartialOutput() throws {
        for text in ["不合法\0", S.long] {
            #expect(throws: Problem.self) { try WorkDayReport.validateSummary(text) }
            #expect(throws: Problem.self) { try WorkDayReport.validateUpcomingNote(text) }
        }
        try WorkDayReport.validateSummary(String(repeating: "字", count: WorkDayReport.summaryLimit))
        let title = String(repeating: "字", count: PlanPolicy.maxTitle)
        let rows = try (0...(Policy.maxNote / PlanPolicy.maxTitle)).map { _ in try completed(title) }
        let input = try WorkDayReport(day: workDay(rows), documents: [:], summary: "")
        #expect(throws: Problem.self) { try input.make(options: .init()) }
    }

    @Test func cancellationPreventsExport() async throws {
        let input = try WorkDayReport(day: workDay([completed()]), documents: [:], summary: "")
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.make(options: .init())
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let writing = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.writingMaterial(options: .init())
        }
        await #expect(throws: CancellationError.self) { try await writing.value }
    }
}
