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
        let report: PlanReport
        let paragraphs: [Paragraph]
    }

    private struct Options: Equatable, Sendable {
        var reasons = false
        var week = WeekReportOptions()
    }

    private enum Source: Sendable {
        case calendar(PlanProjection, PlanFilter, PlanGroup)
        case week(WeekReportInput)

        var title: String {
            switch self {
            case .calendar: return Layout.title
            case .week: return Layout.weekTitle
            }
        }

        func hint(_ options: Options) -> String {
            switch self {
            case .calendar: return options.reasons ? Layout.sensitive : Layout.scope
            case .week:
                if options.week.includeNextWeek { return Layout.current }
                if options.week.includeNotes || options.week.includeDetails { return Layout.check }
                return Layout.summary
            }
        }

        func make(_ options: Options) throws -> PlanReport {
            switch self {
            case let .calendar(page, filter, group):
                return try PlanReport.make(page: page, filter: filter, group: group, includeReasons: options.reasons)
            case .week(let input):
                return try input.make(options: options.week)
            }
        }
    }

    private let model: Workspace
    @ObservedObject private var store: PlanStore
    private let version: UUID
    private let source: Source
    private let onNote: (Document) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var showSource: Bool
    @UIState private var options = Options()
    @UIState private var preview: Preview?
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var saving = false
    @UIState private var invalidated = false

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

    private var stale: Bool { invalidated || store.generation != version || store.issue != nil }
    private var available: PlanReport? { stale || saving ? nil : preview?.report }

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Text(source.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Picker(Layout.view, selection: $showSource) {
                    Text(Layout.preview).tag(false)
                    Text(Layout.source).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button(Layout.close) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, Layout.margin).frame(height: PaperLayout.barHeight)
            Divider()
            Group {
                if stale {
                    Text(Layout.stale).foregroundStyle(Ink.secondary)
                } else if let preview {
                    content(preview)
                } else if let issue {
                    BlankState(symbol: "doc.text", title: Layout.unavailable, detail: issue)
                } else {
                    ProgressView(Layout.opening).controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.sheet)
            Divider()
            footer
        }
        .frame(width: Layout.size.width, height: Layout.size.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: options) { await generate(options) }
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
                            } else {
                                Text(paragraph.styled).font(.body)
                            }
                        }
                    }
                }
            }
            .lineSpacing(Layout.lineGap).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Layout.margin)
        }
        .id(showSource)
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
            if let issue, preview != nil, !stale {
                Text(issue).foregroundStyle(.red).lineLimit(2).help(issue)
            } else if !stale {
                Text(notice ?? source.hint(options)).foregroundStyle(Ink.secondary)
            }
            HStack(spacing: Layout.gap) {
                switches.disabled(stale)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                HStack(spacing: Layout.gap) {
                    Button(Layout.note) { makeNote() }.help(Layout.noteHint)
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
        let work = Task.detached(priority: .userInitiated) { [source] in
            let report = try source.make(input)
            try Task.checkCancellation()
            return Preview(report: report, paragraphs: Paragraph.parse(report.markdown))
        }
        do {
            let next = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
            guard !Task.isCancelled, input == options, !stale else { return }
            preview = next
            Layout.log.info("Report prepared for \(source.title, privacy: .public)")
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, input == options, !stale else { return }
            issue = error.localizedDescription
            Layout.log.error("Report generation failed")
        }
    }

    private func checkedReport() -> PlanReport? {
        guard let report = available else { return nil }
        do {
            try store.checkRevision(version)
            if case .calendar(_, _, .library) = source {
                try store.taskLinks.checkRevision()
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
        do {
            onNote(try report.draft())
            Layout.log.info("Report transferred to note editor")
        } catch {
            issue = error.localizedDescription
            Layout.log.error("Report draft preparation failed")
        }
    }

    private func save() {
        guard let report = available else { return }
        let name = MarkdownExport.filename(report.filename)
        guard let file = MarkdownExport.destination(named: name), checkedReport() != nil else { return }
        let protected = model.shelves.map(\.library.root) + [Desktop.home]
        resetFeedback()
        saving = true
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MarkdownExport.report.write(report.markdown, to: file, excluding: protected)
                }.value
                notice = Layout.saved
                Layout.log.info("Report saved to Markdown")
            } catch {
                issue = error.localizedDescription
                Layout.log.error("Report file export failed")
            }
        }
    }
}
