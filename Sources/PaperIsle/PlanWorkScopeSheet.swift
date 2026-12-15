import SwiftUI
import IsleCore
import OSLog

private enum ScopeRule: String, CaseIterable, Sendable {
    case include = "纳入文件夹", exclude = "排除文件夹", project = "排除项目"

    var ids: WritableKeyPath<PlanWorkScope, Set<String>> {
        switch self {
        case .include: \.includedFolders
        case .exclude: \.excludedFolders
        case .project: \.excludedProjects
        }
    }

    var hint: String {
        switch self {
        case .include: "不勾选时纳入全部。勾选后只纳入所选文件夹及下级项目，排除规则优先。"
        case .exclude: "排除所选文件夹和子文件夹，今后新增的项目也会排除。排除规则优先。"
        case .project: "按项目 ID 排除所有来源的关联任务。导入仅复制甘特图手动隐藏的项目。"
        }
    }

    func conflict(_ id: String, in scope: PlanWorkScope) -> String? {
        switch self {
        case .include: scope.excludedFolders.contains(id) ? "已排除" : nil
        case .exclude: scope.includedFolders.contains(id) ? "已纳入" : nil
        case .project: nil
        }
    }

    func choices(in directory: PlanWorkScope.Directory) -> [PlanWorkScope.Choice] {
        self == .project ? directory.projects : directory.folders
    }

    func label(in scope: PlanWorkScope) -> String { "\(rawValue)  \(scope[keyPath: ids].count)" }
}

private enum ScopeSheetUI {
    static let width: CGFloat = 680, height: CGFloat = 496, rowHeight: CGFloat = 46
    static let line = 1, messageLines = 2
    static let title = "工作范围", rules = "范围规则", selected = "只看已选"
    static let reset = "恢复全部", resetHelp = "清空三类工作范围规则，保留甘特图显示设置。"
    static let deselect = "取消勾选搜索结果", deselectTab = "取消本页勾选"
    static let deselectHelp = "只移除当前页符合搜索条件的规则，其他页和未匹配的规则保持原样。"
    static let importHidden = "导入手动隐藏", importHelp = "将甘特图中手动隐藏的项目加入排除清单。不会导入自动隐藏的已完成项目。"
    static let noImports = "甘特图没有可新增的手动隐藏项目。"
    static let conflictHelp = "请先在另一页取消勾选这个文件夹。"
    static let staleFolder = "文件夹失效", missingProject = "保留 ID"
    static let resolve = "请先取消勾选失效的文件夹，或恢复全部。"
    static let missingHelp = "项目恢复为相同 ID 时仍会排除。"
    static let noSelected = "取消「只看已选」可查看所有选项。"
    static let noFolders = "启用 OmniFocus 并同步后，可在这里选择文件夹。"
    static let noProjects = "有可用项目后，可在这里选择要排除的项目。"
    static let notice = "影响本机视图、统计和报告。保留原始任务及已保存的周快照。"
    static let failed = "无法更新工作范围", warning = "exclamationmark.triangle"
    static let preview = "预览影响", review = "工作范围预览", back = "返回修改", apply = "确认应用"
    static let close = "关闭", readOnly = "仅预览排除项目后的变化，不修改工作范围。"
    static let metrics = "修改前  →  修改后", unavailable = "已失效", arrow = "arrow.right"
    static let projects = "涉及项目", planned = "计划内任务", completed = "实际完成", unfinished = "计划内未完成"
    static let definition = "项目按本周有排期或完成的任务去重。计划内只计独立排期，实际完成按完成时间统计。"
    static let add = "新增", remove = "移除"
    static func date(_ week: Date) -> String { "本周 · \(WeekPolicy.key(week)) 起 · 全部来源，不含临时筛选" }
    static func imported(_ count: Int) -> String { "已将 \(count) 个手动隐藏项目加入排除草稿。" }
}

private struct ScopeSearch: Equatable, Sendable {
    let rule: ScopeRule
    let query: String
    let selected: Set<String>?
    let imported: Bool

    func matches(in directory: PlanWorkScope.Directory, initial: PlanWorkScope) throws -> [PlanWorkScope.Choice] {
        guard PlanChoiceLayout.valid(query) else { throw Problem(PlanChoiceLayout.invalidSearch) }
        let term = query.clean
        return try rule.choices(in: directory).filter { choice in
            try Task.checkCancellation()
            guard selected?.contains(choice.id) != false else { return false }
            // Do not expose unresolvable Gantt IDs until the user explicitly imports them.
            if !choice.available && !initial[keyPath: rule.ids].contains(choice.id) &&
                !(rule == .project && imported) { return false }
            return term.isEmpty || choice.title.localizedCaseInsensitiveContains(term)
                || choice.id.localizedCaseInsensitiveContains(term)
        }
    }
}

private struct ScopeReview: Sendable {
    struct Section: Identifiable, Sendable {
        let id: ScopeRule
        let choices: [PlanWorkScope.Choice]
    }

    let preview: PlanWorkScope.Preview
    let sections: [Section]
    var ruleCount: Int { sections.reduce(.zero) { $0 + $1.choices.count } }

    init(_ preview: PlanWorkScope.Preview, directory: PlanWorkScope.Directory) throws {
        guard !preview.after.unavailable else { throw PlanWorkScope.unavailable }
        self.preview = preview
        var groups = [Section]()
        for rule in ScopeRule.allCases {
            let changed = preview.initial[keyPath: rule.ids].symmetricDifference(preview.draft[keyPath: rule.ids])
            guard !changed.isEmpty else { continue }
            let rows = try rule.choices(in: directory).filter { choice in
                try Task.checkCancellation()
                return changed.contains(choice.id)
            }
            guard rows.count == changed.count else { throw PlanWorkScope.stale }
            groups.append(Section(id: rule, choices: rows))
        }
        guard !groups.isEmpty else { throw PlanWorkScope.invalid }
        sections = groups
    }
}

struct PlanWorkScopeSheet: View {
    private typealias UI = ScopeSheetUI
    private typealias Scope = PlanWorkScope
    private let input: Scope.Input
    private let current: Bool
    private let readOnly: Bool
    private let save: (Scope.Preview) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: Scope
    @UIState private var rule = ScopeRule.include
    @UIState private var query = ""
    @UIState private var selectedOnly = false
    @UIState private var imported = false
    @UIState private var directory: Scope.Directory?
    @UIState private var missingFolders = Set<String>()
    @UIState private var results: (search: ScopeSearch, rows: [Scope.Choice])?
    @UIState private var previewing = false
    @UIState private var review: ScopeReview?
    @UIState private var issue: String?
    @UIState private var notice: String?
    @UIState private var failure: String?

    init(input: PlanWorkScope.Input, current: Bool, readOnly: Bool = false,
         save: @escaping (PlanWorkScope.Preview) throws -> Void) {
        self.input = input
        self.current = current
        self.readOnly = readOnly
        self.save = save
        _draft = UIState(initialValue: input.proposed ?? input.initial)
        _previewing = UIState(initialValue: readOnly || input.proposed != nil)
        if let proposed = input.proposed {
            let project = proposed.excludedProjects != input.initial.excludedProjects
            _rule = UIState(initialValue: project ? .project : .exclude)
            _selectedOnly = UIState(initialValue: true)
        }
    }

    private var blocked: String? { current ? failure : Scope.stale.message }
    private var invalidFolders: Bool {
        !missingFolders.isDisjoint(with: draft.includedFolders) || !missingFolders.isDisjoint(with: draft.excludedFolders)
    }
    private var search: ScopeSearch? {
        guard blocked == nil, directory != nil, !previewing, PlanChoiceLayout.valid(query) else { return nil }
        return ScopeSearch(rule: rule, query: query, selected: selectedOnly ? draft[keyPath: rule.ids] : nil,
                           imported: imported)
    }
    private var canPreview: Bool {
        guard let search else { return false }
        return results?.search == search && !invalidFolders && draft != input.initial
    }

    var body: some View {
        let request = search
        VStack(alignment: .leading, spacing: .zero) {
            if let blocked {
                BlankState(symbol: UI.warning, title: UI.failed, detail: blocked)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let review {
                summary(review.preview)
                Divider()
                ScopeImpactView(impact: review.preview.impact, ruleCount: review.ruleCount,
                                showChart: input.proposed != nil) { changes(review) }
            } else if previewing || directory == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                controls
                Divider()
                choices(request).frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
            }
            Divider()
            footer
        }
        .frame(width: UI.width, height: UI.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .task(id: current) { await loadDirectory() }
        .task(id: request) { if let request { await find(request) } }
        .task(id: previewing && current && directory != nil) { await prepare() }
        .onChange(of: query) { _, _ in issue = nil }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.title3.weight(.semibold))
                Spacer()
                if selectedOnly {
                    Button(query.clean.isEmpty ? UI.deselectTab : UI.deselect) {
                        guard let request = search, let results, request == results.search,
                              request.selected != nil, !results.rows.isEmpty else { return }
                        var next = draft
                        next[keyPath: request.rule.ids].subtract(results.rows.map(\.id))
                        update(next)
                    }
                    .help(UI.deselectHelp)
                    .disabled(results?.search != search || results?.rows.isEmpty != false)
                }
                Button(UI.reset) {
                    draft = Scope()
                    imported = false
                    clearSearch()
                }.disabled(!draft.active).help(UI.resetHelp)
            }
            Picker(UI.rules, selection: Binding(get: { rule }, set: { next in
                guard rule != next else { return }
                rule = next
                clearSearch()
            })) {
                ForEach(ScopeRule.allCases, id: \.self) { tab in Text(tab.label(in: draft)).tag(tab) }
            }.labelsHidden().pickerStyle(.segmented)
            Text(rule.hint).font(.callout).foregroundStyle(Ink.secondary)
            HStack(spacing: PlannerLayout.gap) {
                PlanChoiceSearch(text: $query, prompt: GanttVisibilityUI.manualSearch)
                Toggle(UI.selected, isOn: $selectedOnly).toggleStyle(.checkbox).fixedSize()
                if rule == .project {
                    Button(UI.importHidden) { importHidden() }.fixedSize().help(UI.importHelp)
                        .disabled(!PlanChoiceLayout.valid(query))
                }
            }
        }.padding(PlannerLayout.margin)
    }

    @ViewBuilder private func choices(_ request: ScopeSearch?) -> some View {
        if request == nil {
            BlankState(symbol: UI.warning, title: UI.failed, detail: PlanChoiceLayout.invalidSearch)
        } else if let results, results.search == request {
            let empty = selectedOnly ? UI.noSelected : rule == .project ? UI.noProjects : UI.noFolders
            PlanChoiceList(valid: true, empty: results.rows.isEmpty,
                           hint: query.clean.isEmpty ? empty : GanttVisibilityUI.noResults) {
                ForEach(results.rows) { choice in row(choice, for: results.search) }
            }.id(rule)
        } else {
            ProgressView()
        }
    }

    private func row(_ choice: Scope.Choice, for request: ScopeSearch) -> some View {
        let id = choice.id, key = request.rule.ids
        let checked = draft[keyPath: key].contains(id)
        let conflict = request.rule.conflict(id, in: draft)
        let locked = conflict != nil || (!choice.available && !checked)
        return Toggle(isOn: Binding(get: { draft[keyPath: key].contains(id) }, set: { value in
            guard search == request, !locked else { return }
            var next = draft
            if value { next[keyPath: key].insert(id) }
            else { next[keyPath: key].remove(id) }
            update(next)
        })) {
            HStack(spacing: MistLayout.interval) {
                details(choice)
                if let conflict {
                    Text(conflict).foregroundStyle(Ink.secondary).help(UI.conflictHelp)
                } else if !choice.available {
                    Text(request.rule == .project ? UI.missingProject : UI.staleFolder)
                        .foregroundStyle(Ink.secondary).help(request.rule == .project ? UI.missingHelp : UI.resolve)
                }
            }
        }
        .toggleStyle(.checkbox).disabled(locked)
        .padding(.horizontal, MistLayout.interval).frame(height: UI.rowHeight)
        .background(checked ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func details(_ choice: Scope.Choice) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.compact) {
            Text(verbatim: choice.title).help(choice.title)
            Text(verbatim: GanttVisibilityUI.identifier(choice.id)).font(.caption.monospaced())
                .foregroundStyle(Ink.secondary).help(choice.id)
        }
        .lineLimit(UI.line).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ preview: Scope.Preview) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.review).font(.title3.weight(.semibold))
                Text(UI.metrics).font(.callout).foregroundStyle(Ink.secondary)
                Spacer()
                Text(UI.date(preview.week)).font(.callout).foregroundStyle(Ink.secondary)
            }

            HStack(spacing: .zero) {
                metric(UI.projects, \.projects, preview)
                Divider()
                metric(UI.planned, \.planned, preview)
                Divider()
                metric(UI.completed, \.completed, preview)
                Divider()
                metric(UI.unfinished, \.unfinished, preview)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, PlannerLayout.gap)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .help(UI.definition)
        }.padding(.horizontal, PlannerLayout.margin).padding(.vertical, PlannerLayout.gap)
    }

    private func metric(_ label: String, _ key: KeyPath<Scope.Counts, Int>, _ preview: Scope.Preview) -> some View {
        let before = preview.before[keyPath: key], after = preview.after[keyPath: key]
        return VStack(spacing: MistLayout.gap) {
            Text(label).font(.callout).foregroundStyle(Ink.secondary)
            HStack(spacing: MistLayout.gap) {
                Text(preview.before.unavailable ? UI.unavailable : String(before)).foregroundStyle(Ink.secondary)
                Image(systemName: UI.arrow).font(.caption).foregroundStyle(Ink.secondary)
                Text(verbatim: String(after)).fontWeight(.semibold)
                    .foregroundStyle(preview.before.unavailable || before != after ? Ink.accent : Ink.primary)
            }.font(.title3).monospacedDigit()
        }.frame(maxWidth: .infinity)
    }

    private func changes(_ review: ScopeReview) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                ForEach(review.sections) { group in
                    ForEach(group.choices) { choice in
                        let added = review.preview.draft[keyPath: group.id.ids].contains(choice.id)
                        HStack(spacing: PlannerLayout.gap) {
                            Text(added ? UI.add : UI.remove).foregroundStyle(added ? Ink.accent : Ink.secondary)
                            Text(group.id.rawValue).fontWeight(.medium)
                            details(choice)
                        }.frame(minHeight: UI.rowHeight)
                        Divider()
                    }
                }
            }.padding(PlannerLayout.margin)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.paper)
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if blocked == nil {
                let problem = issue ?? (invalidFolders ? UI.resolve : nil)
                Text(verbatim: problem ?? notice ?? (readOnly ? UI.readOnly : UI.notice)).font(.callout)
                    .lineLimit(UI.messageLines).foregroundStyle(problem == nil ? Ink.secondary : .red)
            }
            Spacer(minLength: .zero)
            Button(readOnly ? UI.close : PlannerLayout.cancel, role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            if !readOnly, blocked == nil, let review {
                Button(UI.back) { self.review = nil; previewing = false }
                Button(UI.apply) { apply(review.preview) }.mistPrimaryAction()
            } else if !readOnly, blocked == nil && !previewing {
                Button(UI.preview) {
                    guard canPreview else { return }
                    issue = nil
                    notice = nil
                    previewing = true
                }.keyboardShortcut(.defaultAction).mistPrimaryAction().disabled(!canPreview)
            }
        }
        .padding(.horizontal, PlannerLayout.margin).frame(height: PlanChoiceLayout.footerHeight)
    }

    private func clearSearch() {
        issue = nil
        notice = nil
        query = ""
        selectedOnly = false
    }

    private func update(_ next: Scope) {
        do {
            try next.validate()
            draft = next
            issue = nil
            notice = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    private func importHidden() {
        guard blocked == nil, rule == .project, !previewing else { return }
        do {
            let ids = try GanttVisibility.decode(input.hidden).hidden.subtracting(draft.excludedProjects)
            guard !ids.isEmpty else { issue = nil; notice = UI.noImports; return }
            var next = draft
            next.excludedProjects.formUnion(ids)
            try next.validate()
            draft = next
            imported = true
            clearSearch()
            selectedOnly = true
            notice = UI.imported(ids.count)
        } catch {
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Rejected Gantt hidden project import")
        }
    }

    private func loadDirectory() async {
        guard blocked == nil, directory == nil else { return }
        let work = Task.detached(priority: .userInitiated) { [input] in
            let options = try input.directory()
            return (options, Set(options.folders.lazy.filter { !$0.available }.map(\.id)))
        }
        do {
            let (options, missing) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, blocked == nil else { return }
            missingFolders = missing
            directory = options
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            PlanArchivePolicy.log.warning("Could not load work scope directory")
        }
    }

    private func find(_ request: ScopeSearch) async {
        guard let directory, search == request else { return }
        let work = Task.detached(priority: .userInitiated) { [input] in
            try request.matches(in: directory, initial: input.initial)
        }
        do {
            let rows = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, search == request else { return }
            results = (request, rows)
        } catch {
            guard !Task.isCancelled, search == request else { return }
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Could not filter work scope directory")
        }
    }

    private func prepare() async {
        guard previewing, blocked == nil, review == nil, let directory else { return }
        let work = Task.detached(priority: .userInitiated) { [input, draft] in
            try ScopeReview(input.preview(draft), directory: directory)
        }
        do {
            let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, blocked == nil, previewing, result.preview.draft == draft else { return }
            review = result
        } catch {
            guard !Task.isCancelled else { return }
            if readOnly { failure = error.localizedDescription }
            else { issue = error.localizedDescription }
            previewing = false
            PlanArchivePolicy.log.warning("Could not preview work scope")
        }
    }

    private func apply(_ preview: Scope.Preview) {
        guard !readOnly, blocked == nil, previewing, preview.initial == input.initial, preview.draft == draft,
              !preview.after.unavailable else { return }
        do {
            try save(preview)
            dismiss()
        } catch {
            failure = error.localizedDescription
            PlanArchivePolicy.log.warning("Rejected work scope confirmation")
        }
    }
}
