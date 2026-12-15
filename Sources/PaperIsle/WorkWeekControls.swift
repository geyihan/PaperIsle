import SwiftUI
import IsleCore

enum WorkWeekUI {
    static let title = "工作周报", entry = "工作周报…", dialog = "work-week", symbol = "calendar.badge.clock"
    static let entryHelp = "按实际完成时间整理本周成果，可切换周次和客户范围。"
    static let search = "关键词"
    static let scope = "报告范围", change = "调整筛选…", all = "全部文件夹", filter = "筛选工作周报"
    static let rule = "仅影响这份周报。选中文件夹后，子目录合并为同一客户。"
    static let sourceRule = "选择客户文件夹后可切换为全部来源。"
    static let prior = "上一周", next = "下一周", last = "上周", current = "本周", date = "选择周内日期"
    static let actual = "实际完成", clients = "涉及客户", projects = "涉及项目", extras = "临时完成"
    static let countHelp = "按已记录的完成时间统计。临时工作已计入实际完成。其他工作不计入客户数，收件箱不计入项目数。"
    static let empty = "所选周没有可汇总的工作", emptyHint = "可调整筛选、选择附加内容或填写本周总结。"
    static let placeholder = "补充本周成果、问题或后续安排…"
    static let overdue = "逾期未完成", upcoming = "下周计划", names = "写作时附客户和项目名"
    static let lateHelp = "本周截至打开时，历史周截至当周末。仅按当前仍未完成的任务统计。"
    static let nextHelp = "按打开报告时的本机排期，列出下一周未完成的任务。"
    static let privateHelp = "仅影响写作素材。关闭时用序号代替名称，任务标题和手写内容仍会保留。"
    static let writingHelp = "整理实际完成、客户成果、计划对比和勾选项，打开系统写作工具。"
    static let privateHint = "写作使用客户和项目代号，原报告保留名称。请核对任务标题和总结。"
    static let namedHint = "写作素材将包含客户和项目名称。请先核对范围。"
    static let hint = "按实际完成时间汇总。计划完成率单独计算，逾期和下周计划以当前本机记录为准。"
    static let discard = "放弃未保存的周报修改？", detail = "当前手写总结将丢失，原计划和周复盘不会改变。"
    static let recovery = "周报已过期。下方仅保留本次手写总结，关闭前可选中复制。"
    static let size = CGSize(width: 936, height: 586)
    static let column: CGFloat = 236, summaryHeight: CGFloat = 108, filterWidth: CGFloat = 436
    static let filterHeight: CGFloat = 340, fieldWidth: CGFloat = 314, padding: CGFloat = 18
    static let metricSize: CGFloat = 22, metricHeight: CGFloat = 76, scopeLines = 3
}

struct WorkWeekNavigation: View {
    private typealias UI = WorkWeekUI
    let input: WorkWeekInput
    let start: Date
    let select: (Date) -> Void

    var body: some View {
        let previous = WeekPolicy.shift(start, by: WeekPolicy.prior)
        let next = WeekPolicy.shift(start, by: WeekPolicy.next).flatMap { $0 <= input.start ? $0 : nil }
        let last = WeekPolicy.shift(input.start, by: WeekPolicy.prior)
        HStack(spacing: WorkDayUI.small) {
            IconButton(WorkDayUI.back, UI.prior) { if let previous { select(previous) } }.disabled(previous == nil)
            DatePicker(UI.date, selection: Binding(get: { start }, set: select),
                       in: PlanPolicy.earliest...input.opened, displayedComponents: .date)
                .labelsHidden().fixedSize().help(UI.date)
            IconButton(WorkDayUI.forward, UI.next) { if let next { select(next) } }.disabled(next == nil)
            Button(UI.last) { if let last { select(last) } }.disabled(last == nil || last == start)
            Button(UI.current) { select(input.start) }.disabled(input.start == start)
        }.fixedSize()
    }
}

struct WorkWeekMetrics: View {
    private typealias UI = WorkWeekUI
    let page: WorkWeekPage

    var body: some View {
        HStack(spacing: .zero) {
            metric(UI.actual, page.week.completed.count, color: Ink.accent)
            Divider()
            metric(UI.clients, page.customers)
            Divider()
            metric(UI.projects, page.projects)
            Divider()
            metric(UI.extras, page.extras)
        }
        .padding(.vertical, MistLayout.interval)
        .frame(height: UI.metricHeight)
        .background(Ink.chrome).help(UI.countHelp)
    }

    private func metric(_ label: String, _ count: Int, color: Color = Ink.primary) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text(label).font(.callout).foregroundStyle(Ink.secondary)
            Text(String(count)).font(.system(size: UI.metricSize, weight: .semibold))
                .monospacedDigit().foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, UI.padding)
        .accessibilityElement(children: .combine)
    }
}

struct WorkWeekControls: View {
    private typealias UI = WorkWeekUI
    let input: WorkWeekInput
    let filter: OmniTodayIndex.Filter
    let page: WorkWeekPage?
    @Binding var draft: WorkWeekDraft
    let select: (OmniTodayIndex.Filter) -> Void
    @Environment(\.appleWritingEnabled) private var writing
    @UIState private var filtering = false

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: MistLayout.interval) {
                    HStack {
                        Text(UI.scope).font(.headline)
                        Spacer()
                        Button(UI.change) { filtering = true }.controlSize(.small)
                    }
                    Text(verbatim: page?.week.scope ?? filter.sources.label)
                        .font(.callout).foregroundStyle(Ink.secondary)
                        .lineLimit(UI.scopeLines).truncationMode(.middle).help(page?.week.scope ?? filter.sources.label)
                    Divider()
                    Text(WorkDayUI.optional).font(.headline)
                    Toggle(UI.overdue, isOn: $draft.includeOverdue).help(UI.lateHelp)
                    Toggle(UI.upcoming, isOn: $draft.includeUpcoming).help(UI.nextHelp)
                    if writing {
                        Divider()
                        Toggle(UI.names, isOn: $draft.includeNames).help(UI.privateHelp)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    WorkDayText(title: WorkDayUI.summary, placeholder: UI.placeholder, text: $draft.summary,
                                validate: WorkWeekReport.validateSummary, limit: WorkWeekReport.summaryLimit)
                        .frame(minHeight: UI.summaryHeight)
                }
                .toggleStyle(.checkbox).padding(WorkDayUI.inset)
                .frame(width: UI.column, alignment: .topLeading)
                .frame(minHeight: geometry.size.height, alignment: .topLeading)
            }
        }
        .frame(width: UI.column).background(Ink.chrome)
        .sheet(isPresented: $filtering) {
            WorkWeekFilterSheet(input: input, draft: filter, select: select)
        }
    }
}

/// Changing a filter here must not write planner preferences or broaden the
/// scope of the parent view. Apply the full validated choice in one step.
private struct WorkWeekFilterSheet: View {
    private typealias UI = WorkWeekUI
    private struct Directory: Sendable {
        let folders: OmniFolderIndex
        let index: OmniTodayIndex
        let branch: String?
        let page: OmniTodayIndex.Page
    }

    let input: WorkWeekInput
    @UIState var draft: OmniTodayIndex.Filter
    let select: (OmniTodayIndex.Filter) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var directory: Directory?
    @UIState private var issue: String?

    private var page: OmniTodayIndex.Page? {
        guard let directory, directory.branch == draft.folderID else { return nil }
        return directory.page
    }

    private var folder: Binding<String?> {
        Binding(get: { draft.folderID }, set: { id in
            guard id != draft.folderID else { return }
            draft = .init(query: draft.query, folderID: id)
            issue = nil
        })
    }

    private var valid: Bool {
        guard let page, !page.folderUnavailable, (try? WorkWeekInput.validate(draft)) != nil else { return false }
        if draft.project == .inbox && !page.selection.allowsInbox { return false }
        if let id = draft.projectID, page.projectLabel(id) == nil { return false }
        if let id = draft.tagID, page.tagLabel(id) == nil { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.filter).font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: MistLayout.interval, verticalSpacing: MistLayout.interval) {
                GridRow {
                    Text(CustomerUI.folder)
                    if let directory {
                        CustomerPicker(name: CustomerUI.folder, empty: UI.all, choices: directory.folders.folders,
                                       labels: directory.folders.folderNames, selection: folder)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                GridRow {
                    Text(CustomerUI.sources)
                    Picker(CustomerUI.sources, selection: $draft.sources) {
                        ForEach(CustomerSources.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).disabled(draft.folderID == nil).help(UI.sourceRule)
                }
                GridRow {
                    Text(PlanGroup.project.label)
                    TodayChoice(project: true, filter: $draft, page: page, width: UI.fieldWidth)
                }
                GridRow {
                    Text(PlanGroup.tag.label)
                    TodayChoice(project: false, filter: $draft, page: page, width: UI.fieldWidth)
                }
                GridRow {
                    Text(UI.search)
                    TextField(OmniTodayUI.search, text: $draft.query).help(OmniTodayUI.queryHelp)
                }
            }
            Text(issue ?? (page != nil && !valid ? CustomerUI.orphan : UI.rule))
                .font(.callout).foregroundStyle(issue == nil && (valid || page == nil) ? Ink.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: .zero)
            HStack {
                Button(OmniTodayUI.reset) { draft = .init(); issue = nil }
                Spacer()
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(CustomerUI.apply) {
                    guard valid else { return }
                    dismiss()
                    select(draft)
                }.disabled(!valid).themedPrimary()
            }
        }
        .padding(UI.padding).frame(width: UI.filterWidth, height: UI.filterHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .task(id: draft.folderID) { await load(folder: draft.folderID) }
    }

    private func load(folder: String?) async {
        issue = nil
        let task = Task.detached(priority: .userInitiated) { [input, directory] in
            let (folders, index) = try directory.map { ($0.folders, $0.index) } ?? input.choices()
            let page = try index.page(now: input.opened, filter: .init(folderID: folder))
            return Directory(folders: folders, index: index, branch: folder, page: page)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await task.value },
                                                               onCancel: { task.cancel() })
            guard !Task.isCancelled, folder == draft.folderID else { return }
            directory = result
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, folder == draft.folderID else { return }
            issue = error.localizedDescription
        }
    }
}
