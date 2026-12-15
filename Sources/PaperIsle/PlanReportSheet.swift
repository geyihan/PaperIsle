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
        static let nextHelp = "附上所选周的下一周当前仍未完成的任务，按本机排期列出。"
        static let summary = "仅含整周快照统计。手写内容和任务标题需要单独勾选。"
        static let check = "包含手写内容或任务标题，分享前请核对预览。"
        static let current = "下周待办取自当前本机排期，包含任务标题。分享前请核对预览。"
        static let failed = "无法写入剪贴板。"
        static let saved = "已保存 Markdown 文件。"
        static let stale = "计划已变化或无法核对。请关闭报告，重新载入本机计划后再生成。"
        static let opening = "正在生成报告…"
        static let unavailable = "无法生成报告"
        static let log = Logger(subsystem: Policy.subsystem, category: "plan-report")
    }

    private struct Preview: Sendable {
        let id = UUID()
        let report: PlanReport
        let paragraphs: [Paragraph]
    }

    private struct Options: Equatable, Sendable {
        var reasons = false
        var week = WeekReportOptions()
        var daily = WorkDayDraft(date: .distantPast)
    }

    private enum Exit { case close, changeDay(Date), note }

    private enum Source: Sendable {
        case calendar(PlanProjection, PlanFilter, PlanGroup)
        case week(WeekReportInput)
        case workDay(WorkDayInput)

        var customerSources: CustomerSources? {
            switch self {
            case .calendar(_, let filter, _): filter.customer?.sources
            case .workDay(let input): input.filter.sources
            case .week: nil
            }
        }

        var title: String {
            switch self {
            case .calendar: return Layout.title
            case .week: return Layout.weekTitle
            case .workDay: return WorkDayUI.title
            }
        }

        func hint(_ options: Options) -> String {
            switch self {
            case .calendar: return options.reasons ? Layout.sensitive : Layout.scope
            case .workDay: return WorkDayUI.hint(options.daily)
            case .week:
                if options.week.includeNextWeek { return Layout.current }
                if options.week.includeNotes || options.week.includeDetails { return Layout.check }
                return Layout.summary
            }
        }

        func make(_ options: Options, day: WorkDayPage?) throws -> PlanReport {
            switch self {
            case let .calendar(page, filter, group):
                return try PlanReport.make(page: page, filter: filter, group: group, includeReasons: options.reasons)
            case .week(let input):
                return try input.make(options: options.week)
            case .workDay:
                guard let day else { throw PlanReport.Format.stale }
                return try day.report(for: options.daily)
            }
        }
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    private let version: UUID
    private let source: Source
    private let onNote: (Document) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appleWritingEnabled) private var appleWritingEnabled
    @UIState private var showSource: Bool
    @UIState private var options = Options()
    @UIState private var preview: Preview?
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var saving = false
    @UIState private var invalidated = false
    @UIState private var page: WorkDayPage?
    @UIState private var savedEdits: WorkDayDraft.Edits?
    @UIState private var pendingExit: Exit?
    @UIState private var verifiedLinks = false
    @UIState private var consent = CustomerReportConsent()
    @UIState private var writing: WorkDayWriting?

    init(model: Workspace, workDay: WorkDayInput, onNote: @escaping (Document) -> Void) {
        self.init(model: model, source: .workDay(workDay), version: workDay.version, showSource: false, onNote: onNote)
        _options = UIState(initialValue: Options(daily: WorkDayDraft(date: PlanPolicy.calendar.startOfDay(for: workDay.opened))))
    }

    init(model: Workspace, page: PlanProjection, filter: PlanFilter, group: PlanGroup, version: UUID,
         showSource: Bool = false, onNote: @escaping (Document) -> Void) {
        self.init(model: model, source: .calendar(page, filter, group), version: version,
                  showSource: showSource, onNote: onNote)
    }

    init(model: Workspace, week: WeekReportInput, version: UUID, onNote: @escaping (Document) -> Void) {
        self.init(model: model, source: .week(week), version: version, showSource: false, onNote: onNote)
    }

    private init(model: Workspace, source: Source, version: UUID, showSource: Bool, onNote: @escaping (Document) -> Void) {
        self.model = model
        self.store = model.plans
        self.source = source
        self.version = version
        self.onNote = onNote
        _showSource = UIState(initialValue: showSource)
    }

    private var daily: WorkDayInput? {
        if case .workDay(let input) = source { return input }
        return nil
    }

    private var stale: Bool {
        invalidated || store.generation != version || store.issue != nil ||
            (source.customerSources != nil && !model.omniEnabled)
    }
    private var edited: Bool { daily != nil && options.daily.needsConfirmation(saved: savedEdits) }
    private var omittingEdits: Bool {
        if case .note = pendingExit { return true }
        return false
    }
    private var approved: Bool { consent.allows(source.customerSources, preview: preview?.id) }
    private var available: PlanReport? { stale || saving || !approved ? nil : preview?.report }

    var body: some View {
        let size = daily == nil ? Layout.size : WorkDayUI.size
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Text(source.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let daily {
                    WorkDayNavigation(date: options.daily.date, opened: daily.opened, select: select)
                        .disabled(stale)
                    Spacer()
                }
                Picker(Layout.view, selection: $showSource) {
                    Text(Layout.preview).tag(false)
                    Text(Layout.source).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(daily != nil && stale)
                if daily == nil { Spacer() }
                Button(Layout.close) { request(.close) }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, Layout.margin).frame(height: PaperLayout.barHeight)
            Divider()
            HStack(spacing: .zero) {
                if daily != nil && !stale {
                    WorkDayControls(draft: dailyBinding, day: page?.day, linkIssue: store.taskLinks.issue,
                                    canWrite: available != nil, write: openWriting)
                        .id(options.daily.date)
                        .disabled(page == nil)
                    Divider()
                }
                reportContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.sheet)
            Divider()
            footer
        }
        .frame(width: size.width, height: size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(saving)
        .interactiveDismissDisabled(writing != nil || saving || edited)
        .sheet(item: $writing) { request in
            AppleWritingSheet(context: request.mode == .summary ? .dailySummary : .dailyReport,
                              text: request.text, isCurrent: { isCurrent(request) },
                              apply: { try applyWriting($0, to: request) })
        }
        .onChange(of: appleWritingEnabled) { _, enabled in
            if !enabled { writing = nil }
            // Existing output consent must never silently expand to writing tools.
            if daily != nil { consent.set(false, for: nil) }
        }
        .alert(omittingEdits ? WorkDayUI.hiddenTitle : WorkDayUI.discard, isPresented: Binding(get: { pendingExit != nil },
               set: { if !$0 { pendingExit = nil } }), presenting: pendingExit) { action in
            Button(omittingEdits ? WorkDayUI.continueToNote : WorkDayUI.discardAction, role: .destructive) { proceed(action) }
            Button(stale ? WorkDayUI.stay : WorkDayUI.keep, role: .cancel) {}
        } message: { _ in Text(omittingEdits ? WorkDayUI.hiddenDetail : WorkDayUI.discardHint) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            if daily != nil { invalidated = true; preview = nil }
        }
        .task(id: options) { await generate(options) }
    }

    @ViewBuilder private var reportContent: some View {
        if stale && daily != nil {
            WorkDayRecovery(draft: options.daily)
        } else if stale {
            Text(Layout.stale).foregroundStyle(Ink.secondary)
        } else if let preview {
            content(preview)
        } else if let issue {
            BlankState(symbol: PlannerLayout.reportIcon, title: Layout.unavailable, detail: issue)
        } else if page?.day.completed.isEmpty == true, options.daily.summary.clean.isEmpty {
            BlankState(symbol: WorkDayUI.icon, title: WorkDayUI.noResults, detail: WorkDayUI.emptyHint)
        } else {
            ProgressView(Layout.opening).controlSize(.small)
        }
    }

    private var dailyBinding: Binding<WorkDayDraft> {
        Binding(get: { options.daily }, set: { next in
            guard !stale, !saving, next != options.daily else { return }
            if !next.options.includeLinks { verifiedLinks = false }
            preview = nil
            consent.set(false, for: nil)
            resetFeedback()
            options.daily = next
        })
    }

    private func select(_ date: Date) {
        guard let daily, !stale, !saving, date >= PlanPolicy.earliest, date <= daily.opened,
              !PlanPolicy.calendar.isDate(date, inSameDayAs: options.daily.date) else { return }
        request(.changeDay(date))
    }

    private func request(_ action: Exit) {
        if edited { pendingExit = action } else { proceed(action) }
    }

    private func proceed(_ action: Exit) {
        pendingExit = nil
        switch action {
        case .close: dismiss()
        case .note: makeNote()
        case .changeDay(let date):
            page = nil
            savedEdits = nil
            dailyBinding.wrappedValue = options.daily.moving(to: date)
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
                            } else if daily != nil, let link = ClippingMarkdown.reference(in: paragraph.text) {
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
            if !stale {
                HStack(spacing: Layout.gap) {
                    if source.customerSources == .all {
                        let token = preview?.id
                        let withWriting = daily != nil && appleWritingEnabled
                        Toggle(withWriting ? WorkDayUI.writingConsent : Layout.approve,
                               isOn: Binding(get: { approved }, set: { granted in
                            guard token == preview?.id else { return }
                            consent.set(granted, for: token)
                            Layout.log.info("Mixed customer report output consent changed, allowed=\(granted, privacy: .public)")
                        }))
                        .toggleStyle(.checkbox).fixedSize().disabled(token == nil)
                        .help(withWriting ? WorkDayUI.writingConsentHint : Layout.approveHint)
                    }
                    if let issue, preview != nil {
                        Text(issue).foregroundStyle(.red).lineLimit(2).help(issue)
                    } else {
                        let hint = notice ?? source.hint(options)
                        Text(hint).foregroundStyle(Ink.secondary).lineLimit(2).help(hint)
                    }
                }
            }
            HStack(spacing: Layout.gap) {
                switches.disabled(stale)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                HStack(spacing: Layout.gap) {
                    Button(Layout.note) {
                        if edited && options.daily.edits != options.daily.exportedEdits {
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
            Toggle(Layout.nextWeek, isOn: option(\.week.includeNextWeek))
                .help(Layout.nextHelp).disabled(WeekPolicy.shift(input.week.start, by: WeekPolicy.next) == nil)
        case .workDay(let input):
            Text(WorkDayUI.synced(input.synced)).foregroundStyle(Ink.secondary)
        }
    }

    private func option(_ key: WritableKeyPath<Options, Bool>) -> Binding<Bool> {
        Binding(get: { options[keyPath: key] }, set: { value in
            // No export may observe the previous, possibly more sensitive preview.
            preview = nil
            resetFeedback()
            options[keyPath: key] = value
        })
    }

    private func generate(_ input: Options) async {
        guard !stale else { return }
        do {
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
            let work = Task.detached(priority: .userInitiated) { [source, page] in
                let report = try source.make(input, day: page)
                try Task.checkCancellation()
                return Preview(report: report, paragraphs: Paragraph.parse(report.markdown))
            }
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
            guard !Task.isCancelled, input == options, !stale else { return }
            preview = next
            if daily == nil {
                Layout.log.info("Report prepared for \(source.title, privacy: .public)")
            } else {
                Layout.log.debug("Prepared work day preview")
            }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == options, !stale else { return }
            issue = error.localizedDescription
            Layout.log.error("Report generation failed")
        }
    }

    private func checkedReport() -> PlanReport? {
        guard let report = available else { return nil }
        do {
            if let daily {
                guard let page else { throw PlanReport.Format.stale }
                try daily.verifyOutput(store: store, page: page, draft: options.daily, current: model.shelves)
            } else {
                try store.checkRevision(version)
                if case .calendar(_, _, .library) = source { try store.taskLinks.checkRevision() }
            }
            return report
        } catch {
            invalidated = true
            preview = nil
            resetFeedback()
            Layout.log.warning("Plan archive could not be verified before report output")
            return nil
        }
    }

    private func openWriting(_ mode: WorkDayWriting.Mode) {
        guard appleWritingEnabled, let page, checkedReport() != nil else { return }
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
        dailyBinding.wrappedValue = try request.applying(text, draft: options.daily, page: page,
                                                        preview: preview?.id, consent: consent)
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
        if daily != nil {
            guard !model.inProgress, model.writable.contains(where: { $0.mode == .local }) else {
                issue = PlannerLayout.noteUnavailable
                return
            }
        }
        do {
            onNote(try report.draft())
            Layout.log.info("Report transferred to note editor")
        } catch {
            issue = error.localizedDescription
            Layout.log.error("Report draft preparation failed")
        }
    }

    private func save() {
        guard let initial = available else { return }
        let name = MarkdownExport.filename(initial.filename)
        guard let file = MarkdownExport.destination(named: name), let report = checkedReport(),
              initial.markdown == report.markdown else { return }
        let protected = model.shelves.map(\.library.root) + [Desktop.home]
        resetFeedback()
        saving = true
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.report.write(report.markdown, to: file, excluding: protected)
                }.value
                if daily != nil { savedEdits = options.daily.exportedEdits }
                notice = Layout.saved
                Layout.log.info("Report saved to Markdown")
            } catch {
                issue = error.localizedDescription
                Layout.log.error("Report file export failed")
            }
        }
    }
}
