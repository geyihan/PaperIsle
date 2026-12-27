import SwiftUI
import OSLog
import IsleCore

extension PlanReport {
    func draft() throws -> Document {
        try PlanPolicy.check(title, "笔记标题", limit: Policy.maxName)
        try MarkdownPolicy.validate(body)
        guard !body.clean.isEmpty else { throw PlanPolicy.invalid }
        return Document(title: title, body: body)
    }
}

/// Selecting all sources changes what the customer view can display.
/// Output requires a separate choice bound to exactly one generated preview.
struct CustomerReportConsent {
    private var approved: UUID?

    mutating func set(_ granted: Bool, for preview: UUID?) {
        approved = granted ? preview : nil
    }

    func allows(_ sources: CustomerSources?, preview: UUID?) -> Bool {
        guard let preview else { return false }
        return sources != .all || approved == preview
    }
}

/// The preview, source view, clipboard and note all use one immutable report.
struct PlanReportSheet: View {
    private enum Layout {
        static let size = CGSize(width: 712, height: 496)
        static let margin: CGFloat = 20, gap: CGFloat = 12, lineGap: CGFloat = 6
        static let titleLevel = 1, sectionLevel = 2
        static let titleSize: CGFloat = 22, sectionSize: CGFloat = 16, sourceSize: CGFloat = 12
        static let title = "计划报告", preview = "预览", source = "Markdown", view = "查看方式"
        static let close = "完成", reasons = "附最近改期原因", note = "转为笔记…"
        static let save = "另存为…", copy = "复制 Markdown", copied = "已复制 Markdown"
        static let reasonHint = "每项只附最近一次改期的原因，可能含工作细节。"
        static let noteHint = "在个人知识库打开新笔记，确认后保存。"
        static let scope = "按当前筛选生成，含任务标题，不附备注和原文。"
        static let sensitive = "报告已包含最近改期原因。"
        static let approve = "已核对本机和 Markdown 任务，允许输出"
        static let approveHint = "全部来源可能含私人任务。勾选后才可复制、另存或转为笔记。改动内容后需重新核对。"
        static let weekTitle = "复盘周报"
        static let notes = "手写复盘", details = "任务明细", nextWeek = "下周待办"
        static let notesHelp = "附上快照保存的工作总结、遇到的问题和改进事项。"
        static let detailsHelp = "附上整周快照中的任务标题和状态，含临时工作。"
        static let nextHelp = "按本机工作范围列出所选周的下一周仍未完成的任务。"
        static let summary = "仅含整周快照统计。手写内容和任务标题需要单独勾选。"
        static let check = "包含手写内容或任务标题，分享前请核对预览。"
        static let current = "下周待办仅含工作范围内的实时排期。快照明细保留整周内容。"
        static let failed = "无法写入剪贴板。"
        static let saved = "已保存 Markdown 文件。"
        static let stale = "计划已变化或无法核对。请关闭报告，重新载入本机计划后再生成。"
        static let expiredDraft = "报告已过期。写作稿包含旧任务信息，已停止展示和输出。关闭后未另存的写作稿会丢失。"
        static let opening = "正在生成报告…"
        static let unavailable = "无法生成报告"
        static let compose = "Apple 智能写作", revise = "继续写作", composing = "整理中…"
        static let result = "写作稿", restore = "恢复原报告"
        static let resultHint = "当前仅输出写作稿。请核对数字与日期，原报告和任务保持不变。"
        static let reviseHelp = "用当前写作稿再次打开系统写作工具。"
        static let dailyHelp = "整理完成明细、工作总结和勾选的待办及计划，打开系统写作工具。不附备注、文档链接和项目路径。"
        static let weekHelp = "整理周统计和勾选的内容，打开系统写作工具。勾选任务明细时包含项目名称与进展。"
        static let projectNotice = "写作素材含项目名称与进展，不含上级路径。请核对标题和勾选项。"
        static let calendarHelp = "整理当前日历范围的统计、任务和排期，打开系统写作工具。不附分组路径和改期原因。"
        static let discardResult = "放弃写作稿？", discardReport = "放弃未保存的报告修改？"
        static let restoreDetail = "未另存的写作稿会丢失。原报告保留在当前窗口。"
        static let closeDetail = "未另存的写作稿或原报告修改会丢失。原始计划和已保存的复盘不会改变。"
        static let noteDetail = "仅转入当前写作稿。原报告中未另存的手写内容、成果选择和待办调整不会单独保留。"
        static let noteTitle = "仅将写作稿转为笔记？"
        static let log = Logger(subsystem: Policy.subsystem, category: "plan-report")
    }

    private struct Preview: Sendable {
        let id = UUID()
        let report: PlanReport
        let paragraphs: [Paragraph]
        let writingText: String?

        init(_ report: PlanReport, writingText: String? = nil) {
            self.report = report
            self.paragraphs = Paragraph.parse(report.markdown)
            self.writingText = writingText
        }
    }

    private struct Options: Equatable, Sendable {
        var editorID = UUID()
        var restored: UUID?
        var layout: ReportLayout?
        var reasons = false
        var meeting: MeetingSummary?
        var week = WeekReportOptions()
        var daily = WorkDayDraft(date: .distantPast)
        var work = WorkWeekDraft(start: .distantPast)
        var workFilter = OmniTodayIndex.Filter()
    }

    private enum Exit {
        case close, changeDay(Date), changeWeek(Date, OmniTodayIndex.Filter, Set<String>?), note, restore
    }

    private enum Source: Sendable {
        case calendar(PlanProjection, PlanFilter, PlanGroup)
        case week(WeekReportInput)
        case workDay(WorkDayInput)
        case workWeek(WorkWeekInput)

        var writingScope: ReportWritingScope? {
            switch self {
            case .calendar(_, let filter, _): ReportWritingScope(calendar: filter.scope)
            case .week, .workWeek: .week
            case .workDay: .day
            }
        }

        var writingHelp: String {
            switch self {
            case .calendar: Layout.calendarHelp
            case .week: Layout.weekHelp
            case .workDay: Layout.dailyHelp
            case .workWeek: WorkWeekUI.writingHelp
            }
        }

        func material(_ options: Options, day: WorkDayPage?, work: WorkWeekPage?) throws -> String {
            switch self {
            case let .calendar(page, filter, _):
                return try PlanReport.writingMaterial(page: page, filter: filter)
            case .week(let input):
                return try input.writingMaterial(options: options.week)
            case .workDay:
                guard let day else { throw PlanReport.Format.stale }
                return try day.writingMaterial(for: options.daily)
            case .workWeek:
                guard let work else { throw PlanReport.Format.stale }
                return try work.report(for: options.work, filter: options.workFilter).writingMaterial(options.work)
            }
        }

        func sources(_ options: Options) -> CustomerSources? {
            switch self {
            case .calendar(_, let filter, _): filter.customer?.sources
            case .workDay(let input): input.filter.sources
            case .workWeek: options.workFilter.sources
            case .week: nil
            }
        }

        var title: String {
            switch self {
            case .calendar: return Layout.title
            case .week: return Layout.weekTitle
            case .workDay: return WorkDayUI.title
            case .workWeek: return WorkWeekUI.title
            }
        }

        func hint(_ options: Options) -> String {
            switch self {
            case .calendar: return options.reasons ? Layout.sensitive : Layout.scope
            case .workDay: return WorkDayUI.hint(options.daily)
            case .workWeek: return WorkWeekUI.hint
            case .week:
                if options.week.includeNextWeek { return Layout.current }
                if options.week.includeNotes || options.week.includeDetails { return Layout.check }
                return Layout.summary
            }
        }

        func make(_ options: Options, day: WorkDayPage?, work: WorkWeekPage?) throws -> PlanReport {
            switch self {
            case let .calendar(page, filter, group):
                return try PlanReport.make(page: page, filter: filter, group: group, includeReasons: options.reasons)
            case .week(let input):
                return try input.make(options: options.week)
            case .workDay:
                guard let day else { throw PlanReport.Format.stale }
                return try day.report(for: options.daily, layout: options.layout)
            case .workWeek:
                guard let work else { throw PlanReport.Format.stale }
                return try work.report(for: options.work, filter: options.workFilter).make(options.work, layout: options.layout)
            }
        }
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    private let version: UUID
    private let source: Source
    private let onNote: (ReportTransfer) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @UIState private var showSource: Bool
    @UIState private var options = Options()
    @AppStorage(CalendarBusyFeed.preference) private var includeCalendar = false
    @UIState private var loadingMeeting: MeetingRequest.Ticket?
    @UIState private var meetingIssue = false
    @UIState private var preview: Preview?
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var saving = false
    @UIState private var invalidated = false
    @UIState private var page: WorkDayPage?
    @UIState private var weekPage: WorkWeekPage?
    @UIState private var savedWeekEdits: WorkWeekDraft.Edits?
    @UIState private var savedEdits: WorkDayDraft.Edits?
    @UIState private var pendingExit: Exit?
    @UIState private var verifiedLinks = false
    @UIState private var consent = CustomerReportConsent()
    @UIState private var writing: WorkDayWriting?
    @UIState private var preparing: ReportWritingTicket?
    @UIState private var reportWriting: ReportWritingRequest?
    @UIState private var composition: Preview?
    @UIState private var savedComposition: UUID?
    @StateObject private var session: ReportSession
    @UIState private var stamp: ReportSourceStamp?
    @UIState private var resumeText: String?

    init(model: Workspace, workDay: WorkDayInput, book: ReportJournal? = nil, onNote: @escaping (ReportTransfer) -> Void) {
        self.init(model: model, source: .workDay(workDay), version: workDay.version, showSource: false, book: book, onNote: onNote)
        if case .daily(let draft) = book?.current.content {
            _options = UIState(initialValue: Options(layout: book?.current.layout, daily: draft))
            return
        }
        _options = UIState(initialValue: Options(daily: WorkDayDraft(date: PlanPolicy.calendar.startOfDay(for: workDay.opened))))
    }

    init(model: Workspace, workWeek: WorkWeekInput, book: ReportJournal? = nil, onNote: @escaping (ReportTransfer) -> Void) {
        self.init(model: model, source: .workWeek(workWeek), version: workWeek.version,
                  showSource: false, book: book, onNote: onNote)
        if case .weekly(var draft) = book?.current.content {
            draft.includeNames = false
            _options = UIState(initialValue: Options(layout: book?.current.layout, work: draft, workFilter: workWeek.filter))
            return
        }
        _options = UIState(initialValue: Options(work: WorkWeekDraft(start: workWeek.start),
                                                workFilter: workWeek.filter))
    }

    init(model: Workspace, page: PlanProjection, filter: PlanFilter, group: PlanGroup, version: UUID,
         showSource: Bool = false, onNote: @escaping (ReportTransfer) -> Void) {
        self.init(model: model, source: .calendar(page, filter, group), version: version,
                  showSource: showSource, onNote: onNote)
    }

    init(model: Workspace, week: WeekReportInput, version: UUID, onNote: @escaping (ReportTransfer) -> Void) {
        self.init(model: model, source: .week(week), version: version, showSource: false, onNote: onNote)
    }

    private init(model: Workspace, source: Source, version: UUID, showSource: Bool,
                 book: ReportJournal? = nil, onNote: @escaping (ReportTransfer) -> Void) {
        _session = StateObject(wrappedValue: ReportSession(home: model.plans.reportHome, book: book))
        _resumeText = UIState(initialValue: book?.current.composition)
        self.model = model
        self.store = model.plans
        self.sync = model.omniRefresh
        self.source = source
        self.version = version
        self.onNote = onNote
        _showSource = UIState(initialValue: showSource)
    }

    private var daily: WorkDayInput? {
        if case .workDay(let input) = source { return input }
        return nil
    }

    private var workWeek: WorkWeekInput? {
        if case .workWeek(let input) = source { return input }
        return nil
    }

    private var customerSources: CustomerSources? { source.sources(options) }
    private var hasNavigation: Bool { daily != nil || workWeek != nil }

    private var requiresOmni: Bool {
        switch source {
        case .calendar(let page, _, _): page.workNeedsCatalog || customerSources != nil
        case .week(let input): options.week.includeNextWeek && input.workScope.requiresCatalog
        case .workDay, .workWeek: true
        }
    }

    private var stale: Bool {
        if requiresOmni && sync.requiresRefresh { return true }
        if invalidated || store.generation != version || store.issue != nil { return true }
        if case .week(let input) = source, options.week.includeNextWeek {
            return !input.canReadSchedule(omniEnabled: model.omniEnabled)
        }
        guard !model.omniEnabled else { return false }
        if case .calendar(let page, _, _) = source, page.workNeedsCatalog { return true }
        return customerSources != nil
    }
    private var sourceEdited: Bool {
        if workWeek != nil {
            return options.work.needsConfirmation(saved: savedWeekEdits)
        }
        return daily != nil && options.daily.needsConfirmation(saved: savedEdits)
    }
    private var unsavedComposition: Bool { composition != nil && composition?.id != savedComposition }
    private var edited: Bool { sourceEdited || unsavedComposition }
    private var canCompose: Bool { appleWritingEnabled && source.writingScope != nil && options.layout == nil && options.meeting == nil }
    private var active: Preview? {
        if let summary = options.meeting, (try? summary.request.check()) == nil { return nil }
        return composition ?? preview
    }
    private var approved: Bool { consent.allows(customerSources, preview: active?.id) }
    private var available: PlanReport? { stale || saving || !approved ? nil : active?.report }

    private var exitPrompt: (title: String, detail: String) {
        switch pendingExit {
        case .restore: return (Layout.discardResult, Layout.restoreDetail)
        case .note:
            return composition == nil ? (WorkDayUI.hiddenTitle, WorkDayUI.hiddenDetail) : (Layout.noteTitle, Layout.noteDetail)
        default:
            if workWeek != nil, composition == nil { return (WorkWeekUI.discard, WorkWeekUI.detail) }
            return composition == nil ? (WorkDayUI.discard, WorkDayUI.discardHint) : (Layout.discardReport, Layout.closeDetail)
        }
    }

    var body: some View {
        let size = workWeek != nil ? WorkWeekUI.size : (daily == nil ? Layout.size : WorkDayUI.size)
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Text(source.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if composition != nil {
                    Text(Layout.result).font(.callout.weight(.medium)).foregroundStyle(Ink.accent)
                } else if let daily {
                    WorkDayNavigation(date: options.daily.date, opened: daily.opened, select: select)
                        .disabled(stale)
                } else if let workWeek {
                    WorkWeekNavigation(input: workWeek, start: options.work.start, select: selectWeek)
                        .disabled(stale)
                }
                if hasNavigation { Spacer() }
                Picker(Layout.view, selection: $showSource) {
                    Text(Layout.preview).tag(false)
                    Text(Layout.source).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(hasNavigation && stale)
                if !hasNavigation { Spacer() }
                if canCompose && !stale { composeButton }
                Button(Layout.close) { request(.close) }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, Layout.margin).frame(height: PaperLayout.barHeight)
            Divider()
            HStack(spacing: .zero) {
                if daily != nil && !stale && composition == nil {
                    WorkDayControls(draft: dailyBinding, day: page?.day, linkIssue: store.taskLinks.issue,
                                    canWrite: available != nil && canCompose, write: openWriting)
                        .id(options.editorID)
                        .disabled(page == nil || resumeText != nil)
                    Divider()
                }
                if let workWeek, !stale, composition == nil {
                    let editor = options.editorID
                    WorkWeekControls(input: workWeek, filter: options.workFilter, page: weekPage,
                                     draft: workBinding, select: { filter, folders in
                                         if editor == options.editorID { selectFilter(filter, folders) }
                                     })
                        .id(editor)
                        .disabled(resumeText != nil)
                    Divider()
                }
                VStack(spacing: .zero) {
                    if hasNavigation, !stale, composition == nil, resumeText == nil {
                        HStack {
                            ReportLayoutPicker(home: store.reportHome, audience: .team, layout: layoutBinding)
                                .id(options.editorID)
                            Spacer()
                            if includeCalendar && CalendarBusyFeed.enabled {
                                Button(options.meeting == nil ? MeetingSchedule.add : MeetingSchedule.remove) {
                                    if options.meeting != nil { resetMeeting() }
                                    else { loadingMeeting = MeetingRequest.Ticket() }
                                }.help(MeetingSchedule.privacy).disabled(loadingMeeting != nil || saving)
                            }
                        }.padding(.horizontal, Layout.margin)
                        Divider()
                    }
                    if meetingIssue {
                        Text(MeetingSchedule.unavailable.message).font(.caption).foregroundStyle(.orange)
                    }
                    if let weekPage, !stale, composition == nil, !showSource {
                        WorkWeekMetrics(page: weekPage)
                        Divider()
                    }
                    reportContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.sheet)
            Divider()
            footer
        }
        .frame(width: size.width, height: size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(saving || preparing != nil)
        .onAppear {
            if let summary = options.meeting, (try? summary.request.check()) == nil {
                resetMeeting()
                meetingIssue = true
            }
            if hasNavigation && stamp == nil {
                stamp = ReportSourceStamp.capture(store: store, shelves: model.shelves)
            }
        }
        .onDisappear { session.flush() }
        .interactiveDismissDisabled(hasNavigation || writing != nil || reportWriting != nil || preparing != nil || saving || edited)
        .sheet(item: $writing) { request in
            AppleWritingSheet(context: request.mode == .summary ? .dailySummary : .dailyReport,
                              text: request.text, isCurrent: { isCurrent(request) },
                              verifySource: { guard isCurrent(request), checkedReport() != nil else { throw AppleWritingUI.stale } },
                              apply: { try applyWriting($0, to: request) })
        }
        .sheet(item: $reportWriting) { request in
            AppleWritingSheet(context: request.ticket.scope.context, text: request.text, openAutomatically: true,
                              isCurrent: { isCurrent(request) },
                              verifySource: { _ = try verifiedOriginal(request) },
                              apply: { try applyReport($0, to: request) })
        }
        .onChange(of: sync.requiresRefresh) { _, required in
            if required && requiresOmni { invalidateSources() }
        }
        .onChange(of: model.omniEnabled) { _, enabled in
            if !enabled && hasNavigation { invalidateSources(); return }
            guard case .week(let input) = source, options.week.includeNextWeek,
                  !input.canReadSchedule(omniEnabled: enabled), composition == nil else { return }
            preparing = nil
            reportWriting = nil
            preview = nil
            options.week.includeNextWeek = false
        }
        .onChange(of: appleWritingEnabled) { _, enabled in
            if !enabled { writing = nil; preparing = nil; reportWriting = nil }
            if !enabled && options.work.includeNames {
                if composition == nil { preview = nil }
                options.work.includeNames = false
            }
            // Existing output consent must never silently expand to writing tools.
            if source.writingScope != nil { consent.set(false, for: nil) }
        }
        .alert(exitPrompt.title, isPresented: Binding(get: { pendingExit != nil },
               set: { if !$0 { pendingExit = nil } }), presenting: pendingExit) { action in
            if case .note = action {
                Button(WorkDayUI.continueToNote, role: .destructive) { proceed(action) }
            } else {
                Button(WorkDayUI.discardAction, role: .destructive) { proceed(action) }
            }
            Button(stale && composition != nil ? PlannerLayout.cancel :
                   (stale ? WorkDayUI.stay : WorkDayUI.keep), role: .cancel) {}
        } message: { _ in Text(exitPrompt.detail) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            if source.writingScope != nil { invalidateSources() }
        }
        .task(id: options) { await generate(options) }
        .task(id: loadingMeeting) { [loadingMeeting] in if let loadingMeeting { await loadMeeting(loadingMeeting) } }
        .onReceive(CalendarBusyFeed.changes) { notification in
            guard options.meeting != nil || loadingMeeting != nil else { return }
            if notification.name == NSApplication.didBecomeActiveNotification,
               let summary = options.meeting, (try? summary.request.check()) != nil { return }
            resetMeeting()
            meetingIssue = true
        }
        .task {
            guard !stale else { return }
            do { try await store.monitorRevision(version) }
            catch {
                guard !Task.isCancelled else { return }
                invalidateSources()
            }
        }
        .task(id: watchesLinks) {
            guard watchesLinks, !stale else { return }
            do { try await store.taskLinks.monitorRevision() }
            catch {
                guard !Task.isCancelled else { return }
                invalidateSources()
            }
        }
        .onChange(of: model.shelves.map(CustomerWorkbenchDocuments.Revision.init)) { _, _ in
            if watchesLinks, !stale, active != nil {
                do { try verifySource() } catch { invalidateSources() }
            }
        }
        .task(id: preparing?.id) { if let preparing { await prepareWriting(preparing) } }
    }

    @ViewBuilder private var reportContent: some View {
        if stale {
            VStack(alignment: .leading, spacing: Layout.gap) {
                if composition != nil {
                    Text(Layout.expiredDraft).foregroundStyle(Ink.secondary).padding(.horizontal, Layout.margin)
                }
                if daily != nil {
                    WorkDayRecovery(draft: options.daily)
                } else if workWeek != nil, !options.work.summary.clean.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Layout.gap) {
                            Text(WorkWeekUI.recovery).foregroundStyle(Ink.secondary)
                            Text(verbatim: options.work.summary).textSelection(.enabled)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(Layout.margin)
                    }
                } else {
                    Text(Layout.stale).foregroundStyle(Ink.secondary).padding(.horizontal, Layout.margin)
                }
            }.padding(.vertical, Layout.gap)
        } else if let preview = active {
            content(preview).id(preview.id)
        } else if let issue {
            BlankState(symbol: PlannerLayout.reportIcon, title: Layout.unavailable, detail: issue)
        } else if let weekPage, !WorkWeekReport(week: weekPage.week).hasContent(options.work) {
            BlankState(symbol: WorkWeekUI.symbol, title: WorkWeekUI.empty, detail: WorkWeekUI.emptyHint)
        } else if page?.day.completed.isEmpty == true, options.daily.summary.clean.isEmpty {
            BlankState(symbol: WorkDayUI.icon, title: WorkDayUI.noResults, detail: WorkDayUI.emptyHint)
        } else {
            ProgressView(Layout.opening).controlSize(.small)
        }
    }

    private var dailyBinding: Binding<WorkDayDraft> {
        let editor = options.editorID
        return Binding(get: { options.daily }, set: { next in
            guard editor == options.editorID else { return }
            guard !stale, !saving, composition == nil, resumeText == nil,
                  next.date == options.daily.date, next != options.daily else { return }
            if !next.options.includeLinks { verifiedLinks = false }
            preview = nil
            consent.set(false, for: nil)
            resetFeedback()
            var value = next
            if value.summary.isEmpty { value.derivedSummary = false }
            options.daily = value
            stageDraft()
        })
    }

    private var workBinding: Binding<WorkWeekDraft> {
        let editor = options.editorID
        return Binding(get: { options.work }, set: { next in
            guard editor == options.editorID else { return }
            guard !stale, !saving, composition == nil, resumeText == nil, next.start == options.work.start,
                  next.reportFolders == options.work.reportFolders,
                  !next.includeNames || appleWritingEnabled, next != options.work else { return }
            if next.highlights != options.work.highlights, let weekPage {
                let count = next.highlights?.count ?? weekPage.week.completed.count
                Layout.log.info("Weekly report highlights changed, listed \(count, privacy: .public)")
            }
            preview = nil
            consent.set(false, for: nil)
            resetFeedback()
            options.work = next
            stageDraft()
        })
    }

    private func selectWeek(_ date: Date) {
        guard let workWeek, !stale, !saving, composition == nil else { return }
        do {
            let start = try WorkWeekInput.monday(containing: date, through: workWeek.opened)
            guard start != options.work.start else { return }
            request(.changeWeek(start, options.workFilter, options.work.reportFolders))
        } catch { issue = error.localizedDescription }
    }

    private func selectFilter(_ filter: OmniTodayIndex.Filter, _ folders: Set<String>?) {
        guard workWeek != nil, !stale, !saving, composition == nil,
              filter != options.workFilter || folders != options.work.reportFolders else { return }
        do {
            try WorkWeekInput.validate(filter, reportFolders: folders)
            request(.changeWeek(options.work.start, filter, folders))
        } catch { issue = error.localizedDescription }
    }

    private func select(_ date: Date) {
        guard let daily, !stale, !saving, date >= PlanPolicy.earliest, date <= daily.opened,
              !PlanPolicy.calendar.isDate(date, inSameDayAs: options.daily.date) else { return }
        request(.changeDay(date))
    }

    private var layoutBinding: Binding<ReportLayout?> {
        let editor = options.editorID
        return Binding(get: { options.layout }, set: { next in
            guard editor == options.editorID else { return }
            guard hasNavigation, !stale, !saving, composition == nil, resumeText == nil,
                  next != options.layout, next?.audience != .external else { return }
            preview = nil
            preparing = nil
            writing = nil
            reportWriting = nil
            resetOutput()
            options.layout = next
            stageDraft()
        })
    }

    private func stageDraft() {
        guard let stamp else { return }
        let source = stamp.usingLinks(watchesLinks).restricted(to: page?.libraries ?? weekPage?.libraries)
        let text = composition?.writingText ?? resumeText
        let snapshot = active?.report.markdown
        if let daily {
            let context = ReportContext(kind: .day, date: options.daily.date, filter: daily.filter)
            session.stage(ReportEntry(context: context, source: source, content: .daily(options.daily),
                                      composition: text, snapshot: snapshot, layout: options.layout))
        } else if workWeek != nil {
            let context = ReportContext(kind: .week, date: options.work.start, filter: options.workFilter,
                                        folders: options.work.reportFolders)
            session.stage(ReportEntry(context: context, source: source, content: .weekly(options.work),
                                      composition: text, snapshot: snapshot, layout: options.layout))
        }
    }

    private func checkHistory(_ entry: ReportEntry) throws {
        guard !stale, !saving, entry.context.zone == TimeZone.current.identifier else { throw ReportPolicy.stale }
        try entry.source.check(store: store, shelves: model.shelves)
    }

    private func restoreHistory(_ entry: ReportEntry) throws {
        try checkHistory(entry)
        var next = options
        switch entry.content {
        case .delivery, .period: throw ReportPolicy.invalid
        case .daily(let draft): next.daily = draft
        case .weekly(var draft):
            draft.includeNames = false
            next.work = draft
        }
        let restored = try session.restore(entry.id)
        next.editorID = UUID()
        next.layout = restored.layout
        next.meeting = nil
        loadingMeeting = nil
        composition = nil
        resumeText = restored.composition
        preview = nil
        verifiedLinks = false
        resetOutput()
        options = next
    }

    private func pinDraft() {
        guard hasNavigation, !stale else { return }
        if session.book == nil && session.pending == nil { stageDraft() }
        session.flush(pin: true)
    }

    private func request(_ action: Exit) {
        if hasNavigation {
            if session.flush(pin: true) { proceed(action) }
            return
        }
        if case .restore = action, !unsavedComposition { proceed(action); return }
        if edited { pendingExit = action } else { proceed(action) }
    }

    private func proceed(_ action: Exit) {
        pendingExit = nil
        switch action {
        case .close: dismiss()
        case .note: makeNote()
        case .restore:
            composition = nil
            resumeText = nil
            stageDraft()
            savedComposition = nil
            resetOutput()
            Layout.log.info("Restored original report")
        case .changeDay(let date):
            session.reset()
            resumeText = nil
            page = nil
            savedEdits = nil
            preview = nil
            resetOutput()
            verifiedLinks = false
            options.editorID = UUID()
            resetMeeting()
            options.daily = options.daily.moving(to: date)
        case .changeWeek(let start, let filter, let folders):
            guard !stale, !saving, composition == nil else { return }
            session.reset()
            resumeText = nil
            weekPage = nil
            preview = nil
            savedWeekEdits = nil
            resetOutput()
            resetMeeting()
            options = Options(layout: options.layout, work: WorkWeekDraft(start: start, reportFolders: folders),
                              workFilter: filter)
        }
    }

    private func content(_ value: Preview) -> some View {
        ScrollView {
            Group {
                if showSource {
                    Text(verbatim: value.report.markdown)
                        .font(.system(size: Layout.sourceSize, design: .monospaced))
                } else {
                    LazyVStack(alignment: .leading, spacing: Layout.gap) {
                        ForEach(value.paragraphs) { paragraph in
                            if paragraph.role == .heading {
                                Text(verbatim: paragraph.text)
                                    .font(headingFont(paragraph.level))
                                    .foregroundStyle(paragraph.level > Layout.sectionLevel ? Ink.secondary : Ink.primary)
                                    .accessibilityAddTraits(.isHeader)
                            } else if daily != nil || workWeek != nil, let link = ClippingMarkdown.reference(in: paragraph.text) {
                                Label {
                                    Text(Paragraph(id: paragraph.id, text: link.title, role: .body).styled)
                                } icon: { Image(systemName: WorkDayUI.referenceIcon) }
                                .foregroundStyle(Ink.secondary).help(link.key.link)
                            } else {
                                Text(paragraph.styled).font(.body)
                            }
                        }
                    }
                }
            }
            .lineSpacing(Layout.lineGap).modifier(PreviewSelection(enabled: approved))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Layout.margin)
        }
        .id(showSource)
    }

    private struct PreviewSelection: ViewModifier {
        let enabled: Bool
        func body(content: Content) -> some View {
            if enabled { content.textSelection(.enabled) }
            else { content.textSelection(.disabled) }
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case Layout.titleLevel: return .system(size: Layout.titleSize, weight: .semibold)
        case Layout.sectionLevel: return .system(size: Layout.sectionSize, weight: .semibold)
        default: return .callout.weight(.medium).monospacedDigit()
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            if hasNavigation {
                ReportSaveBar(session: session, pin: pinDraft, close: { dismiss() }, model: model, valid: !stale,
                              verify: checkHistory, restore: restoreHistory)
            }
            if !stale {
                HStack(spacing: Layout.gap) {
                    if customerSources == .all {
                        let token = active?.id
                        Toggle(canCompose ? WorkDayUI.writingConsent : Layout.approve,
                               isOn: Binding(get: { approved }, set: { granted in
                            guard token == active?.id else { return }
                            consent.set(granted, for: token)
                            Layout.log.info("Mixed customer report output consent changed, allowed=\(granted, privacy: .public)")
                        }))
                        .toggleStyle(.checkbox).fixedSize().disabled(token == nil)
                        .help(canCompose ? WorkDayUI.writingConsentHint : Layout.approveHint)
                    }
                    if let issue, preview != nil {
                        Text(issue).foregroundStyle(.red).lineLimit(2).help(issue)
                    } else {
                        let hint = notice ?? outputHint
                        Text(hint).foregroundStyle(Ink.secondary).lineLimit(2).help(hint)
                    }
                }
            }
            HStack(spacing: Layout.gap) {
                if composition != nil {
                    Button(Layout.restore) { request(.restore) }.disabled(stale)
                } else {
                    switches.disabled(stale)
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                HStack(spacing: Layout.gap) {
                    Button(Layout.note) {
                        if sourceEdited && (composition != nil || options.daily.edits != options.daily.exportedEdits) {
                            request(.note)
                        } else { makeNote() }
                    }.help(Layout.noteHint)
                    Button(Layout.save) { save() }
                    Button(Layout.copy) { copy() }.themedPrimary()
                }.disabled(available == nil)
            }
        }
        .font(.callout).padding(.horizontal, Layout.margin).padding(.vertical, Layout.gap)
    }

    private func resetFeedback() { issue = nil; notice = nil }

    private var outputHint: String {
        if composition != nil { return Layout.resultHint }
        if workWeek != nil, canCompose { return options.work.includeNames ? WorkWeekUI.namedHint : WorkWeekUI.privateHint }
        if case .week = source, canCompose, options.week.includeDetails { return Layout.projectNotice }
        return source.hint(options)
    }

    private func resetOutput() {
        consent.set(false, for: nil)
        showSource = false
        resetFeedback()
    }

    @ViewBuilder private var switches: some View {
        switch source {
        case .calendar(let page, _, _):
            if page.stats.postponed > .zero {
                Toggle(Layout.reasons, isOn: option(\.reasons)).help(Layout.reasonHint)
            }
        case .week(let input):
            Toggle(Layout.notes, isOn: option(\.week.includeNotes))
                .help(Layout.notesHelp).disabled(input.week.notes == WeekNotes())
            Toggle(Layout.details, isOn: option(\.week.includeDetails))
                .help(Layout.detailsHelp).disabled(input.week.entries.isEmpty)
            let accessible = input.canReadSchedule(omniEnabled: model.omniEnabled)
            Toggle(Layout.nextWeek, isOn: option(\.week.includeNextWeek))
                .help(accessible ? Layout.nextHelp : PlanWorkScope.unavailable.message)
                .disabled(!accessible || WeekPolicy.shift(input.week.start, by: WeekPolicy.next) == nil)
        case .workDay(let input):
            Text(WorkDayUI.synced(input.synced)).foregroundStyle(Ink.secondary)
        case .workWeek(let input):
            Text(WorkDayUI.synced(input.synced)).foregroundStyle(Ink.secondary)
        }
    }

    private func option(_ key: WritableKeyPath<Options, Bool>) -> Binding<Bool> {
        Binding(get: { options[keyPath: key] }, set: { value in
            guard composition == nil, !stale, !saving, options[keyPath: key] != value else { return }
            // No export may observe the previous, possibly more sensitive preview.
            preview = nil
            consent.set(false, for: nil)
            resetFeedback()
            options[keyPath: key] = value
        })
    }

    private func resetMeeting() {
        loadingMeeting = nil
        meetingIssue = false
        guard options.meeting != nil else { return }
        let retireSnapshot = preview != nil && session.pending?.snapshot == preview?.report.markdown
        preview = nil
        consent.set(false, for: nil)
        options.meeting = nil
        // Do not flush a pending preview with retired totals on close. Keep
        // the user's draft and leave previously saved versions untouched.
        if retireSnapshot { stageDraft() }
    }

    private func loadMeeting(_ id: MeetingRequest.Ticket) async {
        guard loadingMeeting == id, !Task.isCancelled else { return }
        let weekly = workWeek != nil
        let date = weekly ? options.work.start : options.daily.date
        guard hasNavigation, !stale, composition == nil else { loadingMeeting = nil; return }
        defer { if loadingMeeting == id { loadingMeeting = nil } }
        do {
            let request = try MeetingRequest(on: date, revision: id.revision)
            let worker = Task.detached(priority: .userInitiated) { try MeetingSummary.read(request, weekly: weekly) }
            let value = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                              onCancel: { worker.cancel() })
            try request.check()
            guard loadingMeeting == id, !stale, composition == nil, !saving, preparing == nil,
                  writing == nil, reportWriting == nil, resumeText == nil,
                  (weekly ? options.work.start : options.daily.date) == date else { return }
            meetingIssue = false
            preview = nil
            consent.set(false, for: nil)
            options.meeting = value
        } catch {
            if loadingMeeting == id { meetingIssue = true }
        }
    }

    private func generate(_ input: Options) async {
        guard !stale else { return }
        do {
            if let workWeek, weekPage?.matches(start: input.work.start, filter: input.workFilter,
                                               reportFolders: input.work.reportFolders) != true {
                let load = Task.detached(priority: .userInitiated) {
                    try WorkWeekPage(input: workWeek, start: input.work.start, filter: input.workFilter,
                                     reportFolders: input.work.reportFolders)
                }
                let result = try await withTaskCancellationHandler(operation: { try await load.value },
                                                                    onCancel: { load.cancel() })
                guard !Task.isCancelled, input == options, !stale else { return }
                weekPage = result
            }
            if let weekPage, !WorkWeekReport(week: weekPage.week).hasContent(input.work) { return }
            if let daily, page?.day.date != input.daily.date {
                let load = Task.detached(priority: .userInitiated) { try daily.load(date: input.daily.date) }
                let result = try await withTaskCancellationHandler(operation: { try await load.value },
                                                                    onCancel: { load.cancel() })
                guard !Task.isCancelled, input == options, !stale else { return }
                page = result
            }
            if page?.day.completed.isEmpty == true, input.daily.summary.clean.isEmpty { return }
            // Avoid rereading the link file on every keystroke. All output
            // paths perform a second, unconditional revision check.
            if !verifiedLinks, let daily, input.daily.options.includeLinks, let day = page?.day {
                try daily.verifyLinks(store: store, day: day, current: model.shelves)
                verifiedLinks = true
            }
            let work = Task.detached(priority: .userInitiated) { [source, page, weekPage] in
                let report = try source.make(input, day: page, work: weekPage)
                try Task.checkCancellation()
                if let summary = input.meeting {
                    try summary.request.check()
                    return Preview(try summary.appending(to: report))
                }
                return Preview(report)
            }
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
            guard !Task.isCancelled, input == options, !stale else { return }
            try input.meeting?.request.check()
            if watchesLinks {
                if let workWeek, let weekPage { try workWeek.verifyMounts(page: weekPage, current: model.shelves) }
                if let daily, let page { try daily.verifyMounts(day: page.day, current: model.shelves) }
            }
            if let text = resumeText {
                try verifySource()
                composition = Preview(try ReportWritingRequest.render(text, to: next.report), writingText: text)
                resumeText = nil
            }
            preview = next
            if session.pending != nil { stageDraft() }
            else if let active { session.completeSnapshot(active.report.markdown) }
            if !hasNavigation {
                Layout.log.info("Report prepared for \(source.title, privacy: .public)")
            } else {
                Layout.log.debug("Prepared work report preview")
            }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == options, !stale else { return }
            issue = error.localizedDescription
            Layout.log.error("Report generation failed")
        }
    }

    private var watchesLinks: Bool {
        if case .calendar(_, _, .library) = source { return true }
        return options.daily.options.includeLinks || options.work.includeLinks
    }

    private func invalidateSources() {
        invalidated = true
        preview = nil
        preparing = nil
        reportWriting = nil
        writing = nil
        consent.set(false, for: nil)
        resetFeedback()
        Layout.log.warning("Report source changed")
    }

    private func verifySource() throws {
        try options.meeting?.request.check()
        if let daily {
            guard let page else { throw PlanReport.Format.stale }
            try daily.verifyOutput(store: store, page: page, draft: options.daily, current: model.shelves)
        } else if let workWeek {
            guard let weekPage else { throw PlanReport.Format.stale }
            try workWeek.verifyOutput(store: store, page: weekPage, draft: options.work, filter: options.workFilter, current: model.shelves)
        } else {
            try store.checkRevision(version)
            if case .calendar(_, _, .library) = source { try store.taskLinks.checkRevision() }
        }
    }

    private func checkedReport() -> PlanReport? {
        guard let report = available else { return nil }
        do {
            try verifySource()
            return report
        } catch {
            invalidateSources()
            return nil
        }
    }

    private var composeButton: some View {
        Button(action: startWriting) {
            if preparing != nil {
                ProgressView().controlSize(.small).accessibilityLabel(Layout.composing)
            } else {
                Label(composition == nil ? Layout.compose : Layout.revise, systemImage: AppleWritingUI.symbol)
                    .labelStyle(.titleAndIcon)
            }
        }
        .fixedSize()
        .disabled(available == nil || preparing != nil || writing != nil || reportWriting != nil)
        .help(!approved && customerSources == .all ? WorkDayUI.writingConsentHint :
                (composition == nil ? source.writingHelp : Layout.reviseHelp))
    }

    private func startWriting() {
        guard canCompose, let scope = source.writingScope, writing == nil, reportWriting == nil,
              preparing == nil, checkedReport() != nil else { return }
        resetFeedback()
        do {
            preparing = try ReportWritingTicket(scope: scope, preview: active?.id,
                                                sources: customerSources, consent: consent)
            Layout.log.info("Preparing writing material for \(source.title, privacy: .public)")
        } catch {
            issue = error.localizedDescription
            Layout.log.warning("Report writing permission unavailable")
        }
    }

    private func matches(_ ticket: ReportWritingTicket) -> Bool {
        canCompose && available != nil &&
            ticket.matches(preview: active?.id, sources: customerSources, consent: consent)
    }

    private func prepareWriting(_ ticket: ReportWritingTicket) async {
        defer { if preparing?.id == ticket.id { preparing = nil } }
        guard matches(ticket), preparing?.id == ticket.id else { return }
        do {
            let work = Task.detached(priority: .userInitiated) { [source, page, weekPage, options, text = composition?.writingText] in
                let material = try text ?? source.material(options, day: page, work: weekPage)
                return try ReportWritingRequest(ticket: ticket, text: material)
            }
            let request = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                 onCancel: { work.cancel() })
            guard !Task.isCancelled, preparing?.id == ticket.id, matches(ticket), checkedReport() != nil else { return }
            reportWriting = request
            Layout.log.info("Report writing material ready")
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, preparing?.id == ticket.id, matches(ticket) else { return }
            issue = error.localizedDescription
            Layout.log.warning("Rejected report writing material")
        }
    }

    private func isCurrent(_ request: ReportWritingRequest) -> Bool {
        reportWriting?.id == request.id && matches(request.ticket)
    }

    private func verifiedOriginal(_ request: ReportWritingRequest) throws -> PlanReport {
        guard isCurrent(request), let report = checkedReport() else { throw AppleWritingUI.stale }
        return report
    }

    private func applyReport(_ text: String, to request: ReportWritingRequest) throws {
        let current = try verifiedOriginal(request)
        let result = try request.applying(text, to: current, preview: active?.id,
                                          sources: customerSources, consent: consent)
        if hasNavigation {
            pinDraft()
            guard session.pending == nil else { throw ReportPolicy.unavailable }
        }
        composition = Preview(result, writingText: text)
        stageDraft()
        resetOutput()
        Layout.log.info("Confirmed writing draft opened as a separate report")
    }

    private func openWriting(_ mode: WorkDayWriting.Mode) {
        guard canCompose, composition == nil, preparing == nil, reportWriting == nil,
              let page, checkedReport() != nil else { return }
        resetFeedback()
        do {
            writing = try WorkDayWriting(mode: mode, draft: options.daily, page: page,
                                         preview: preview?.id, consent: consent)
            Layout.log.info("Daily writing preview opened")
        } catch {
            issue = error.localizedDescription
            Layout.log.warning("Rejected daily writing input")
        }
    }

    private func isCurrent(_ request: WorkDayWriting) -> Bool {
        appleWritingEnabled && writing?.id == request.id && available != nil &&
            request.matches(draft: options.daily, preview: preview?.id, consent: consent)
    }

    private func applyWriting(_ text: String, to request: WorkDayWriting) throws {
        guard isCurrent(request), let page, checkedReport() != nil else { throw AppleWritingUI.stale }
        let updated = try request.applying(text, draft: options.daily, page: page,
                                           preview: preview?.id, consent: consent)
        pinDraft()
        guard session.pending == nil else { throw ReportPolicy.unavailable }
        dailyBinding.wrappedValue = updated
        Layout.log.info("Daily writing result applied to draft")
    }

    private func copy() {
        guard let report = checkedReport() else { return }
        resetFeedback()
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(report.markdown, forType: .string) else {
            issue = Layout.failed
            Layout.log.error("Report pasteboard write failed")
            return
        }
        notice = Layout.copied
        Layout.log.info("Report copied")
    }

    private func makeNote() {
        guard let report = checkedReport() else { return }
        guard model.canSwitchEditor, model.writable.contains(where: { $0.mode == .local }) else {
            issue = PlannerLayout.noteUnavailable
            Layout.log.warning("Report retained because the personal library is unavailable")
            return
        }
        do {
            if hasNavigation {
                pinDraft()
                guard session.pending == nil else { return }
            }
            let captured = stamp ?? ReportSourceStamp.capture(store: store, shelves: model.shelves)
            let proof = captured.usingLinks(watchesLinks).restricted(to: page?.libraries ?? weekPage?.libraries ?? [])
            let transfer = ReportTransfer(document: try report.draft(), source: proof, requiresOmni: requiresOmni)
            try transfer.check(store: store, shelves: model.shelves, enabled: model.omniEnabled,
                               needsRefresh: sync.requiresRefresh)
            onNote(transfer)
            Layout.log.info("Report transferred to note editor")
        } catch {
            issue = error.localizedDescription
            Layout.log.error("Report draft preparation failed")
        }
    }

    private func save() {
        guard let initial = available, let token = active?.id else { return }
        let name = MarkdownExport.filename(initial.filename)
        guard let file = MarkdownExport.destination(named: name), let report = checkedReport(),
              active?.id == token, initial.markdown == report.markdown else { return }
        pinDraft()
        guard !hasNavigation || session.canExportText else { return }
        resetFeedback()
        saving = true
        Task {
            defer { saving = false }
            do {
                guard !stale, active?.id == token, approved else { throw PlanReport.Format.stale }
                try verifySource()
                let protected = model.shelves.map(\.library.root) + [Desktop.home]
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.report.write(report.markdown, to: file, excluding: protected)
                }.value
                if let composition { savedComposition = composition.id }
                else if daily != nil { savedEdits = options.daily.exportedEdits }
                else if workWeek != nil { savedWeekEdits = options.work.edits }
                notice = Layout.saved
                Layout.log.info("Report saved to Markdown")
            } catch {
                issue = error.localizedDescription
                Layout.log.error("Report file export failed")
            }
        }
    }
}
