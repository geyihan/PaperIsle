import SwiftUI
import IsleCore
import OSLog

enum GanttVisibilityUI {
    static let title = "项目显示", heading = "甘特图项目显示", hideHere = "在甘特图中隐藏此项目"
    static let showIcon = "eye", hiddenIcon = "eye.slash", hide = "隐藏", completed = "隐藏已完成项目"
    static let completedHelp = "当前来源和分组内，项目的所有任务都已完成时隐藏，包括其他日期、父任务和临时工作。有未完成任务时自动恢复。"
    static let scope = "只影响本机甘特图。手动隐藏的项目跨时段生效，不会修改日历或 OmniFocus。"
    static let auto = "已完成，自动隐藏", bulk = "隐藏搜索结果", restore = "恢复全部"
    static let restoreHelp = "清除所有时段的手动隐藏记录，并关闭自动隐藏已完成项目"
    static let noMatch = "当前时段和筛选范围内没有匹配的项目。收件箱和无项目不参与隐藏。"
    static let reset = "重置甘特图显示设置", failed = "无法更改项目显示"
    static let range = "项目范围", period = "本期项目", manualSearch = "搜索名称、路径或 ID"
    static let manualScope = "列出所有时段和文件夹的手动隐藏记录。恢复后仍遵循时段、筛选和自动隐藏规则。"
    static let workScope = "仅列出工作范围内的项目。恢复全部会保留范围外的手动隐藏，自动隐藏开关仍全局生效。"
    static let scopedRestore = "清除工作范围内的手动隐藏记录，并关闭自动隐藏已完成项目"
    static let scopedRestoreManual = "清除工作范围内的手动隐藏记录，保留自动隐藏设置"
    static let noHidden = "没有手动隐藏的项目", noResults = "请检查项目名称、路径或 ID。"
    static let emptyHelp = "可在「本期项目」中勾选隐藏。仅由完成状态自动隐藏的项目不会列在这里。"
    static let restoreOne = "恢复", keep = "撤回", pending = "待恢复", restoreSearch = "恢复搜索结果"
    static let restoreManual = "恢复全部手动", restoreManualHelp = "清除全部手动隐藏记录，保留自动隐藏设置"
    static let undo = "撤销", undoHelp = "撤销最近一次甘特图项目显示修改", undoIcon = "arrow.uturn.backward"
    static let here = "本期", outside = "其他时段或范围", unknown = "无有效来源", stillHidden = "仍将自动隐藏"
    static let tabWidth: CGFloat = 220, manualHeight: CGFloat = 52
    static func manual(_ count: Int) -> String { "全部手动隐藏 \(count)" }
    static func identifier(_ id: String) -> String { "ID  \(id)" }
    static func pendingSummary(_ count: Int, _ remaining: Int) -> String {
        "待恢复 \(count) 个 · 仍手动隐藏 \(remaining) 个"
    }
    static let apply = "确定", width: CGFloat = 620, height: CGFloat = 460
    static let lines = 1
    static func hidden(_ count: Int) -> String { "已隐藏 \(count)" }
    static func tasks(_ count: Int) -> String { "本期 \(count) 项" }
    static func summary(_ manual: Int, _ current: Int) -> String { "手动隐藏 \(manual) 个项目 · 本期隐藏 \(current) 个" }
    static func empty(_ count: Int) -> String { "本期已隐藏 \(count) 个项目。可调整项目显示或清除筛选。" }
}

struct GanttVisibilityButton: View {
    private typealias UI = GanttVisibilityUI
    let listing: GanttListing?
    let open: () -> Void

    var body: some View {
        let count = listing?.hiddenIDs.count ?? .zero
        let title = count > .zero ? UI.hidden(count) : UI.title
        let active = listing.map { $0.visibility != GanttVisibility() } ?? false
        let icon = active ? UI.hiddenIcon : UI.showIcon
        Button(action: open) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize()
                Image(systemName: icon)
            }
        }
        .accessibilityLabel(UI.title).accessibilityValue(UI.hidden(count))
        .help(UI.heading).disabled(listing == nil)
    }
}

struct GanttVisibilitySheet: View {
    private typealias UI = GanttVisibilityUI
    private typealias Project = GanttProjection.Project
    private enum Tab: Hashable { case period, manual }
    private let projects: [Project]
    private let items: [PlanItem]
    private let catalog: OmniCatalog?
    private let scoped: Bool
    private let reserved: Int
    private let current: Bool
    private let save: (GanttVisibility) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: GanttVisibility
    @UIState private var query = ""
    @UIState private var issue: String?
    @UIState private var tab = Tab.period
    // Keep pending rows across tab changes. A new selection in the period
    // list starts a new batch with that selection as its bounded baseline.
    @UIState private var listed: Set<String>
    @UIState private var index: GanttHiddenIndex?
    @UIState private var indexIssue: String?

    init(projects: [GanttProjection.Project], items: [PlanItem], catalog: OmniCatalog?,
         scoped: Bool, reserved: Int,
         initial: GanttVisibility, current: Bool,
         save: @escaping (GanttVisibility) throws -> Void) {
        self.projects = projects.filter { GanttVisibility.canHide($0.id) }
        self.items = items
        self.catalog = catalog
        self.scoped = scoped
        self.reserved = reserved
        self.current = current
        self.save = save
        _draft = UIState(initialValue: initial)
        _listed = UIState(initialValue: initial.hidden)
    }

    var body: some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        let manual = tab == .manual
        let matches = !valid || manual ? [] : term.isEmpty ? projects :
            projects.filter { $0.title.localizedCaseInsensitiveContains(term) }
        let results = manual && valid && current ? (try? index?.search(query)) ?? [] : []
        VStack(alignment: .leading, spacing: .zero) {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                HStack {
                    Text(UI.heading).font(.title3.weight(.semibold))
                    Spacer()
                    Toggle(UI.completed, isOn: $draft.hideCompleted).toggleStyle(.checkbox)
                        .help(UI.completedHelp).disabled(!current)
                }
                Text(scoped ? UI.workScope : (manual ? UI.manualScope : UI.scope))
                    .font(.callout).foregroundStyle(Ink.secondary)
                HStack(spacing: MistLayout.interval) {
                    Picker(UI.range, selection: Binding(get: { tab }, set: select)) {
                        Text(UI.period).tag(Tab.period)
                        Text(UI.manual(draft.hidden.count)).tag(Tab.manual)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: UI.tabWidth)
                    PlanChoiceSearch(text: $query, prompt: manual ? UI.manualSearch : PlanChoiceLayout.searchHint)
                    if manual {
                        Button(UI.restoreSearch) { restore(Set(results.map(\.id))) }
                            .disabled(term.isEmpty || !results.contains { draft.hidden.contains($0.id) })
                    } else {
                        Button(UI.bulk) { hide(matches) }
                            .disabled(term.isEmpty || matches.isEmpty || !current)
                    }
                }
            }.padding(PlannerLayout.margin)
            Divider()
            if manual {
                manualList(results, valid: valid)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Ink.paper)
            } else {
                PlanChoiceList(valid: valid, empty: matches.isEmpty, hint: UI.noMatch) {
                    ForEach(matches) { project in row(project) }
                }
            }
            Divider()
            footer(valid: valid)
        }
        .frame(width: UI.width, height: UI.height)
        .task(id: tab == .manual && current) { await buildIndex() }
        .onChange(of: query) { _, _ in issue = nil }
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func footer(valid: Bool) -> some View {
        HStack(spacing: MistLayout.interval) {
            if tab == .manual {
                Button(UI.restoreManual) { restore(listed) }
                    .disabled(draft.hidden.isEmpty || !current || index == nil || !valid)
                    .help(scoped ? UI.scopedRestoreManual : UI.restoreManualHelp)
            } else {
                Button(UI.restore) { draft = GanttVisibility(); listed = []; issue = nil }
                    .disabled(draft == GanttVisibility() || !current)
                    .help(scoped ? UI.scopedRestore : UI.restoreHelp)
            }
            if let problem = current ? issue : GanttVisibility.stale.message {
                Text(verbatim: problem).foregroundStyle(.red).font(.callout)
            } else {
                let count = draft.hidden.count
                Text(tab == .manual ? UI.pendingSummary(listed.count - count, count)
                     : UI.summary(count, projects.lazy.filter { draft.hides($0) }.count))
                    .font(.callout).foregroundStyle(Ink.secondary).monospacedDigit()
            }
            Spacer(minLength: .zero)
            Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(UI.apply) { apply() }.keyboardShortcut(.defaultAction).mistPrimaryAction()
                .disabled(!current || !valid || indexIssue != nil)
        }
        .padding(.horizontal, PlannerLayout.margin)
        .frame(height: PlanChoiceLayout.footerHeight)
    }

    @ViewBuilder
    private func manualList(_ results: [GanttHiddenIndex.Row], valid: Bool) -> some View {
        if !current {
            Spacer()
        } else if let indexIssue {
            BlankState(symbol: UI.hiddenIcon, title: UI.failed, detail: indexIssue)
        } else if index == nil {
            ProgressView()
        } else if listed.isEmpty && valid {
            BlankState(symbol: UI.showIcon, title: UI.noHidden, detail: UI.emptyHelp)
        } else {
            PlanChoiceList(valid: valid, empty: results.isEmpty, hint: UI.noResults) {
                ForEach(results) { project in manualRow(project) }
            }
        }
    }

    private func status(_ project: GanttHiddenIndex.Row) -> String {
        switch project.status {
        case .unavailable: UI.unknown
        case .outside: UI.outside
        case .current: project.completed && draft.hideCompleted ? UI.stillHidden : UI.here
        }
    }

    private func manualRow(_ project: GanttHiddenIndex.Row) -> some View {
        let hidden = draft.hidden.contains(project.id)
        return HStack(spacing: MistLayout.interval) {
            VStack(alignment: .leading) {
                Text(verbatim: project.title).help(project.title)
                Text(verbatim: UI.identifier(project.id)).font(.caption.monospaced())
                    .foregroundStyle(Ink.secondary).help(project.id)
            }.lineLimit(UI.lines).truncationMode(.middle)
            Spacer()
            if !hidden { Text(UI.pending).font(.callout).foregroundStyle(Ink.accent) }
            Text(status(project)).font(.callout).foregroundStyle(Ink.secondary).fixedSize()
            Button(hidden ? UI.restoreOne : UI.keep) {
                guard current, listed.contains(project.id) else { return }
                if hidden { restore([project.id]) }
                else { draft.hidden.insert(project.id); issue = nil }
            }
        }
        .padding(.horizontal, MistLayout.interval).frame(height: UI.manualHeight)
        .background(hidden ? .clear : Ink.selected, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func select(_ value: Tab) {
        guard tab != value else { return }
        query = ""
        issue = nil
        index = nil
        indexIssue = nil
        tab = value
    }

    private func buildIndex() async {
        guard current, tab == .manual, index == nil else { return }
        let hidden = listed
        let work = Task.detached(priority: .userInitiated) { [items, catalog, projects] in
            try GanttHiddenIndex(items: items, catalog: catalog, projects: projects, hidden: hidden)
        }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        guard !Task.isCancelled, current, tab == .manual, listed == hidden else { return }
        switch result {
        case .success(let built): index = built
        case .failure(let error):
            indexIssue = error.localizedDescription
            PlanArchivePolicy.log.warning("Could not load manually hidden Gantt projects")
        }
    }

    private func restore(_ ids: Set<String>) {
        guard current, tab == .manual, index != nil else { return }
        do {
            try draft.restore(ids, from: listed)
            issue = nil
        } catch {
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Rejected stale Gantt visibility selection")
        }
    }

    private func row(_ project: Project) -> some View {
        let hidden = draft.hidden.contains(project.id)
        return HStack(spacing: MistLayout.interval) {
            Text(verbatim: project.title).lineLimit(UI.lines).truncationMode(.middle).help(project.title)
            Spacer()
            if project.allCompleted && draft.hideCompleted && !hidden {
                Text(UI.auto).font(.callout).foregroundStyle(Ink.secondary)
            }
            Text(UI.tasks(project.rows.count)).monospacedDigit().font(.callout).foregroundStyle(Ink.secondary)
            Toggle(UI.hide, isOn: Binding(get: { draft.hidden.contains(project.id) }, set: { value in
                if value { hide([project]) }
                else { draft.hidden.remove(project.id); listed = draft.hidden; issue = nil }
            })).toggleStyle(.checkbox).disabled(!current)
                .accessibilityLabel(UI.hide + project.title)
        }
        .padding(.horizontal, MistLayout.interval).frame(height: PlanChoiceLayout.rowHeight)
        .background(hidden ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func hide(_ matches: [Project]) {
        guard current, !matches.isEmpty else { return }
        let next = draft.hidden.union(matches.map(\.id))
        guard next.count + reserved <= PlanPolicy.maxPreferences else { issue = GanttVisibility.full.message; return }
        if next != draft.hidden {
            draft.hidden = next
            listed = next
        }
        issue = nil
    }

    private func apply() {
        guard current, PlanChoiceLayout.valid(query) else { return }
        do {
            try save(draft)
            dismiss()
        } catch {
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Rejected Gantt visibility change")
        }
    }
}
