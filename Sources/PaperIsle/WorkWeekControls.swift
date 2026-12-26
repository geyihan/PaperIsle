import SwiftUI
import IsleCore
import OSLog

enum WorkWeekUI {
    static let title = "工作周报", entry = "工作周报…", dialog = "work-week", symbol = "calendar.badge.clock"
    static let entryHelp = "按实际完成时间整理工作周报，可切换周次、合并客户并精选成果。"
    static let search = "关键词"
    static let scope = "报告范围", change = "调整筛选…", all = "全部文件夹", filter = "筛选工作周报"
    static let rule = "仅影响这份周报。选中文件夹后，子目录合并为同一客户。"
    static let sourceRule = "选择客户文件夹后可切换为全部来源。"
    static let prior = "上一周", next = "下一周", last = "上周", current = "本周", date = "选择周内日期"
    static let actual = "实际完成", clients = "涉及客户", projects = "涉及项目", extras = "临时完成"
    static let countHelp = "按已记录的完成时间统计。临时工作已计入实际完成。其他工作不计入客户数，收件箱不计入项目数。"
    static let empty = "所选周没有可汇总的工作", emptyHint = "可调整筛选、选择附加内容或填写本周总结。"
    static let placeholder = "补充本周成果、问题或后续安排…"
    static let openFocus = "未完成的本周重点"
    static let overdue = "逾期未完成", upcoming = "下周计划", names = "写作时附客户和项目名"
    static let lateHelp = "本周截至打开时，历史周截至当周末。仅按当前仍未完成的任务统计。"
    static let nextHelp = "按打开报告时的本机排期，列出下一周未完成的任务。"
    static let privateHelp = "仅影响写作素材。关闭时用序号代替名称，任务标题和手写内容仍会保留。"
    static let writingHelp = "按精选范围整理工作成果、计划对比和勾选项，打开系统写作工具。"
    static let privateHint = "写作使用客户和项目代号，原报告保留名称。请核对任务标题和总结。"
    static let namedHint = "写作素材将包含客户和项目名称。请先核对范围。"
    static let hint = "按实际完成时间汇总。计划完成率单独计算，逾期和下周计划以当前本机记录为准。"
    static let discard = "放弃未保存的周报修改？", detail = "未另存的手写总结和成果选择将丢失，原计划和周复盘不会改变。"
    static let recovery = "周报已过期。下方仅保留本次手写总结，关闭前可选中复制。"
    static let size = CGSize(width: 936, height: 586)
    static let column: CGFloat = 236, summaryHeight: CGFloat = 108, filterWidth: CGFloat = 436
    static let filterHeight: CGFloat = 382, fieldWidth: CGFloat = 314, padding: CGFloat = 18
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
    let select: (OmniTodayIndex.Filter, Set<String>?) -> Void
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
                    if let page {
                        Divider()
                        WorkWeekHighlightsControl(week: page.week, draft: $draft)
                    }
                    Divider()
                    Text(WorkDayUI.optional).font(.headline)
                    Toggle(WorkDayUI.links, isOn: $draft.includeLinks).help(WorkDayUI.linkHint)
                    Toggle(UI.openFocus, isOn: $draft.includeOpenFocus)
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
            WorkWeekFilterSheet(input: input, draft: filter, reportFolders: draft.reportFolders, select: select)
        }
    }
}

/// Changing a filter here must not write planner preferences or broaden the
/// scope of the parent view. Apply the full validated choice in one step.
private struct WorkWeekFilterSheet: View {
    private typealias UI = WorkWeekUI
    private typealias Filter = OmniTodayIndex.Filter
    private enum Mode: String, CaseIterable {
        case single = "单选", combined = "合并客户"
    }
    private enum Layout {
        static let mode = "客户选择方式", reset = "重置", breadth = "客户范围"
        static let choose = "请至少勾选一个客户文件夹。"
        static let merge = "含子文件夹。父子文件夹同时选中时，任务归入最近的已选客户，只统计一次。"
        static let local = "仅影响这份周报。更改客户会重置项目筛选。"
        static let modeWidth: CGFloat = 184, mergedHeight: CGFloat = 438, folderWidth: CGFloat = 340
        static func count(_ value: Int) -> String { "已选 \(value) 个客户" }
        static func projects(_ value: Int) -> String { "可选 \(value) 个项目" }
    }

    /// The directory is immutable for this report. Narrow the project picker
    /// again whenever the chosen branches change, including same-sized edits.
    private struct Branch: Sendable, Equatable {
        let folder: String?
        let combined: Set<String>?
        let sources: CustomerSources
    }

    let input: WorkWeekInput
    @UIState private var draft: Filter
    @UIState private var reportFolders: Set<String>?
    private let select: (Filter, Set<String>?) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var index: OmniTodayIndex?
    @UIState private var result: (branch: Branch, page: OmniTodayIndex.Page)?
    @UIState private var failure: String?
    @UIState private var issue: String?
    @UIState private var search = ""

    init(input: WorkWeekInput, draft: OmniTodayIndex.Filter, reportFolders: Set<String>?,
         select: @escaping (OmniTodayIndex.Filter, Set<String>?) -> Void) {
        self.input = input
        _draft = UIState(initialValue: draft)
        _reportFolders = UIState(initialValue: reportFolders)
        self.select = select
    }

    private var combined: Bool { reportFolders != nil }
    private var request: Branch? {
        guard index != nil, reportFolders?.isEmpty != true else { return nil }
        return Branch(folder: draft.folderID, combined: reportFolders, sources: draft.sources)
    }
    private var page: OmniTodayIndex.Page? {
        guard let result, result.branch == request else { return nil }
        return result.page
    }

    private var mode: Binding<Mode> {
        Binding(get: { combined ? .combined : .single }, set: { next in
            guard combined != (next == .combined) else { return }
            switch next {
            case .combined:
                reportFolders = draft.folderID.map { [$0] } ?? []
                if draft.folderID == nil { draft.project = .all }
                draft.folderID = nil
            case .single:
                // Preserve an unambiguous choice without picking a random
                // member from a set or keeping mixed sources at global scope.
                if let ids = reportFolders, ids.count == TaskFacetSelection.projectLimit {
                    draft.folderID = ids.first
                } else {
                    draft = Filter(query: draft.query)
                }
                reportFolders = nil
            }
            search = ""
            issue = nil
        })
    }

    private var folder: Binding<String?> {
        Binding(get: { draft.folderID }, set: { id in
            guard !combined, id != draft.folderID else { return }
            draft = Filter(query: draft.query, folderID: id)
            issue = nil
        })
    }

    private var chosen: Binding<Set<String>> {
        Binding(get: { reportFolders ?? [] }, set: { ids in
            guard combined, ids != reportFolders, ids.count <= PlanPolicy.maxPreferences else { return }
            reportFolders = ids
            draft.project = .all
            issue = nil
        })
    }

    private var validation: String? {
        if let failure { return failure }
        if combined && !PlanChoiceLayout.valid(search) { return PlanChoiceLayout.invalidSearch }
        if reportFolders?.isEmpty == true { return Layout.choose }
        if let issue { return issue }
        do { try WorkWeekInput.validate(draft, reportFolders: reportFolders) }
        catch { return error.localizedDescription }
        guard let page else { return nil }
        if page.folderUnavailable || draft.project == .inbox && !page.selection.allowsInbox { return CustomerUI.orphan }
        if let id = draft.projectID, page.projectLabel(id) == nil { return OmniTodayUI.outside }
        if let id = draft.tagID, page.tagLabel(id) == nil { return CustomerUI.orphan }
        return nil
    }
    private var valid: Bool { page != nil && validation == nil }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Text(UI.filter).font(.title3.weight(.semibold))
                Spacer()
                Picker(Layout.mode, selection: mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: Layout.modeWidth)
            }.padding(UI.padding)
            Divider()
            HStack(spacing: .zero) {
                if combined {
                    Group {
                        if let index {
                            WorkWeekCustomerList(directory: index.folders, selected: chosen, query: $search)
                        } else if failure == nil {
                            ProgressView().controlSize(.small)
                        }
                    }.frame(width: Layout.folderWidth)
                    Divider()
                }
                fields
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: MistLayout.interval) {
                Button(Layout.reset) {
                    draft = Filter()
                    reportFolders = nil
                    search = ""
                    issue = nil
                }
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(CustomerUI.apply) {
                    guard valid else { return }
                    PlanArchivePolicy.log.info("Weekly report filter applied, merged=\(combined), folders=\(reportFolders?.count ?? .zero)")
                    dismiss()
                    select(draft, reportFolders)
                }.disabled(!valid).themedPrimary()
            }.padding(.horizontal, UI.padding).frame(height: PlanChoiceLayout.footerHeight)
        }
        .frame(width: combined ? UI.filterWidth + Layout.folderWidth : UI.filterWidth,
               height: combined ? Layout.mergedHeight : UI.filterHeight)
        .mistSheet().foregroundStyle(Ink.primary)
        .task { await loadDirectory() }
        .task(id: request) { if let request { await load(request) } }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Grid(alignment: .leading, horizontalSpacing: MistLayout.interval, verticalSpacing: MistLayout.interval) {
                GridRow {
                    if let reportFolders {
                        Text(Layout.breadth)
                        HStack {
                            Text(Layout.count(reportFolders.count)).fontWeight(.medium)
                            Spacer()
                            if let page { Text(Layout.projects(page.projects.count)).foregroundStyle(Ink.secondary) }
                        }.monospacedDigit().frame(height: PlannerLayout.stripHeight)
                    } else {
                        Text(CustomerUI.folder)
                        if let index {
                            CustomerPicker(name: CustomerUI.folder, empty: UI.all, choices: index.folders.folders,
                                           labels: index.folders.folderNames, selection: folder)
                        } else if failure == nil {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                GridRow {
                    Text(CustomerUI.sources)
                    Picker(CustomerUI.sources, selection: $draft.sources) {
                        ForEach(CustomerSources.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).disabled(!combined && draft.folderID == nil).help(UI.sourceRule)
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
            if combined {
                Divider()
                Text(Layout.merge).font(.callout).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let problem = validation
            let hint = combined ? Layout.local : UI.rule
            Text(verbatim: problem ?? (page == nil ? CustomerUI.loading : hint))
                .font(.callout).foregroundStyle(problem == nil || problem == Layout.choose ? Ink.secondary : Color.red)
                .lineLimit(CustomerUI.lines).help(problem ?? hint)
            Spacer(minLength: .zero)
        }
        .padding(UI.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func loadDirectory() async {
        guard index == nil else { return }
        let job = Task.detached(priority: .userInitiated) { [input] in try input.choices().1 }
        do {
            let value = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            index = value
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            PlanArchivePolicy.log.warning("Weekly report customer directory unavailable")
        }
    }

    private func load(_ branch: Branch) async {
        guard let index, branch == request else { return }
        issue = nil
        let job = Task.detached(priority: .userInitiated) { [opened = input.opened] in
            let filter = Filter(folderID: branch.folder, sources: branch.sources)
            try WorkWeekInput.validate(filter, reportFolders: branch.combined)
            return try index.page(now: opened, filter: filter, reportFolders: branch.combined)
        }
        do {
            let page = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, branch == request else { return }
            result = (branch, page)
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, branch == request else { return }
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Weekly report project filter unavailable")
        }
    }
}
