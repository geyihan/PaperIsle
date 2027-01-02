import SwiftUI
import IsleCore

private enum PlannerSmartViewUI {
    static let menuTitle = "智能视图"
    static let menuIcon = "sparkles.rectangle.stack"
    static let save = "保存当前为智能视图…"
    static let edit = "编辑智能视图…"
    static let apply = "应用"
    static let remove = "删除"
    static let noViews = "暂无保存的智能视图"
    static let defaultName = "未命名智能视图"
    static let name = "名称"
    static let target = "打开位置"
    static let date = "日期范围"
    static let source = "任务来源"
    static let query = "搜索"
    static let railQuery = "未分级搜索"
    static let allSources = "全部来源"
    static let unfinished = "只看未完成"
    static let cancelled = "显示已取消"
    static let unavailable = "隐藏不可用任务"
    static let cancel = "取消"
    static let confirm = "保存"
    static let invalidName = "请输入有效的智能视图名称。"
    static let invalidQuery = "搜索条件包含控制字符或超过长度上限。"
    static let invalidCombination = "只看未完成不能和显示已取消同时启用，也不能用于复盘。"
    static let saved = "已保存智能视图。"
    static let removed = "已删除智能视图。"
    static let failed = "智能视图未保存。"
}

struct PlannerSmartViewEditor: Identifiable {
    let id = UUID()
    let originalID: UUID?
    let view: PlannerSmartView

    init(originalID: UUID? = nil, view: PlannerSmartView) {
        self.originalID = originalID
        self.view = view
    }
}

struct PlannerSmartViewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: PlannerSmartView
    @UIState private var issue: String?
    let save: (PlannerSmartView) -> Void

    init(view: PlannerSmartView, save: @escaping (PlannerSmartView) -> Void) {
        _draft = State(initialValue: view)
        self.save = save
    }

    private var canSave: Bool { (try? draft.validate()) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(PlannerSmartViewUI.menuTitle).font(.headline)
            Form {
                TextField(PlannerSmartViewUI.name, text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(saveDraft)
                Picker(PlannerSmartViewUI.target, selection: $draft.target) {
                    ForEach(PlannerSmartView.Target.allCases) { target in
                        Text(target.label).tag(target)
                    }
                }
                Picker(PlannerSmartViewUI.date, selection: $draft.dateRule) {
                    ForEach(PlannerSmartView.DateRule.allCases) { rule in
                        Text(rule.label).tag(rule)
                    }
                }
                Picker(PlannerSmartViewUI.source, selection: $draft.source) {
                    Text(PlannerSmartViewUI.allSources).tag(Optional<PlanOrigin>.none)
                    ForEach(PlanOrigin.allCases) { origin in
                        Text(origin.label).tag(Optional(origin))
                    }
                }
                if draft.target == .taskBoard {
                    TextField(PlannerSmartViewUI.query, text: $draft.boardQuery)
                        .textFieldStyle(.roundedBorder)
                }
                if draft.target == .quadrants {
                    TextField(PlannerSmartViewUI.query, text: $draft.quadrantQuery)
                        .textFieldStyle(.roundedBorder)
                    TextField(PlannerSmartViewUI.railQuery, text: $draft.quadrantRailQuery)
                        .textFieldStyle(.roundedBorder)
                }
                Toggle(PlannerSmartViewUI.unfinished, isOn: $draft.onlyUnfinished)
                Toggle(PlannerSmartViewUI.cancelled, isOn: $draft.showCancelled)
                Toggle(PlannerSmartViewUI.unavailable, isOn: $draft.hideUnavailable)
            }
            if let issue { Text(issue).foregroundStyle(.red).font(.callout) }
            HStack {
                Spacer()
                Button(PlannerSmartViewUI.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(PlannerSmartViewUI.confirm, action: saveDraft)
                    .keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: 430)
        .mistSheet().foregroundStyle(Ink.primary)
        .onChange(of: draft.onlyUnfinished) { _, _ in validateDraft() }
        .onChange(of: draft.showCancelled) { _, _ in validateDraft() }
        .onChange(of: draft.dateRule) { _, _ in validateDraft() }
        .onChange(of: draft.name) { _, _ in issue = nil }
        .onChange(of: draft.boardQuery) { _, _ in issue = nil }
        .onChange(of: draft.quadrantQuery) { _, _ in issue = nil }
        .onChange(of: draft.quadrantRailQuery) { _, _ in issue = nil }
    }

    private func validateDraft() {
        guard draft.onlyUnfinished && (draft.showCancelled || draft.dateRule == .review) else {
            issue = nil
            return
        }
        issue = PlannerSmartViewUI.invalidCombination
    }

    private func saveDraft() {
        do {
            try draft.validate()
            save(draft)
        } catch let error as PlannerSmartView.Validation {
            switch error {
            case .invalidCombination: issue = PlannerSmartViewUI.invalidCombination
            case .invalidName: issue = PlannerSmartViewUI.invalidName
            case .invalidQuery: issue = PlannerSmartViewUI.invalidQuery
            default: issue = PlannerSmartViewUI.failed
            }
        } catch {
            issue = PlannerSmartViewUI.failed
        }
    }
}

extension PlanCenter {
    var smartViewStore: PlannerSmartViewStore { PlannerSmartViewStore(home: store.reportHome) }

    @ViewBuilder
    var smartViewMenu: some View {
        Menu {
            if viewingCalendar || viewingTaskBoard || viewingQuadrants {
                viewTemplateEntry
                Divider()
            }
            if smartViews.isEmpty {
                Text(PlannerSmartViewUI.noViews).foregroundStyle(Ink.secondary)
            } else {
                ForEach(smartViews) { view in
                    Menu(view.name) {
                        Button(PlannerSmartViewUI.apply) { applySmartView(view) }
                        Button(PlannerSmartViewUI.edit) {
                            smartViewEditor = .init(originalID: view.id, view: view)
                        }
                        Divider()
                        Button(PlannerSmartViewUI.remove, role: .destructive) { removeSmartView(view) }
                    }
                }
            }
            Divider()
            Button(PlannerSmartViewUI.save) { presentSmartViewEditor() }
        } label: {
            Label(PlannerSmartViewUI.menuTitle, systemImage: PlannerSmartViewUI.menuIcon)
        }
        .disabled(importing || writes.busy || store.issue != nil || entering)
        .help(PlannerSmartViewUI.menuTitle)
    }

    func loadSmartViews() {
        smartViews = smartViewStore.load()
        PlanArchivePolicy.log.debug("Loaded planner smart views, count=\(smartViews.count, privacy: .public)")
    }

    func presentSmartViewEditor() {
        guard !entering, !importing, !writes.busy, store.issue == nil else { return }
        smartViewEditor = .init(view: currentSmartViewDraft())
    }

    private func currentSmartViewDraft() -> PlannerSmartView {
        let target: PlannerSmartView.Target = switch section {
        case .taskBoard: .taskBoard
        case .quadrants: .quadrants
        default: .calendar
        }
        let dateRule: PlannerSmartView.DateRule = switch filter.scope {
        case .day: .today
        case .week: .currentWeek
        case .month: .currentMonth
        case .unscheduled: .unscheduled
        case .review: .review
        }
        return PlannerSmartView(name: PlannerSmartViewUI.defaultName, target: target, dateRule: dateRule,
                                source: filter.source, onlyUnfinished: onlyUnfinished,
                                showCancelled: filter.showCancelled, hideUnavailable: filter.hideUnavailable,
                                boardQuery: boardSession.board.query,
                                quadrantQuery: boardSession.quadrants.query,
                                quadrantRailQuery: boardSession.quadrants.railQuery)
    }

    func applySmartView(_ view: PlannerSmartView) {
        guard !entering, !importing, !writes.busy, store.issue == nil else { return }
        do {
            let application = try view.application(now: .now)
            var next = application.filter
            next.customer = nil
            next.selected.removeAll()
            filter = next
            onlyUnfinished = application.onlyUnfinished
            boardSession.board.query = view.boardQuery
            boardSession.quadrants.query = view.quadrantQuery
            boardSession.quadrants.railQuery = view.quadrantRailQuery
            switch application.target {
            case .calendar:
                goalSelection = nil
                section = .calendar
            case .taskBoard:
                boardSession.board.goalFilterID = nil
                boardSession.board.weekScope = .all
                boardSession.board.period = TaskBoardPeriod(unit: boardUnit(for: next.scope), focus: next.focus,
                                                            subset: boardSubset(for: next.scope))
                boardDisplayRevision = UUID()
                section = .taskBoard
            case .quadrants:
                let range = TaskBoardPeriod(unit: boardUnit(for: next.scope), focus: next.focus,
                                            subset: boardSubset(for: next.scope))
                boardSession.quadrants.setRange(range, saved: store.preferences.quadrantConfig)
                section = .quadrants
            }
            clearFeedback()
            savePageState()
            PlanArchivePolicy.log.info("Applied planner smart view, target=\(view.target.rawValue, privacy: .public), rule=\(view.dateRule.rawValue, privacy: .public)")
        } catch {
            problem = error.localizedDescription
            PlanArchivePolicy.log.warning("Planner smart view rejected during apply")
        }
    }

    private func boardUnit(for scope: PlanScope) -> TaskBoardPeriod.Unit {
        switch scope {
        case .day, .unscheduled: .day
        case .week, .review: .week
        case .month: .month
        }
    }

    private func boardSubset(for scope: PlanScope) -> TaskBoardPeriod.Subset {
        scope == .unscheduled ? .unscheduled : .period
    }

    func saveSmartView(_ view: PlannerSmartView, replacing id: UUID?) {
        do {
            var next = smartViews
            let saved: PlannerSmartView
            if let id, next.contains(where: { $0.id == id }) {
                saved = PlannerSmartView(id: id, name: view.name, target: view.target, dateRule: view.dateRule,
                                        source: view.source, onlyUnfinished: view.onlyUnfinished,
                                        showCancelled: view.showCancelled, hideUnavailable: view.hideUnavailable,
                                        boardQuery: view.boardQuery, quadrantQuery: view.quadrantQuery,
                                        quadrantRailQuery: view.quadrantRailQuery)
                next[next.firstIndex(where: { $0.id == id })!] = saved
                try saved.validate()
                try smartViewStore.save(next)
            } else {
                next = try smartViewStore.upserting(view, into: next)
                try smartViewStore.save(next)
            }
            smartViews = next
            smartViewEditor = nil
            feedback = PlannerSmartViewUI.saved
        } catch {
            problem = error.localizedDescription
            PlanArchivePolicy.log.error("Planner smart view was not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    func removeSmartView(_ view: PlannerSmartView) {
        do {
            let next = try smartViewStore.removing(id: view.id, from: smartViews)
            try smartViewStore.save(next)
            smartViews = next
            feedback = PlannerSmartViewUI.removed
        } catch {
            problem = error.localizedDescription
            PlanArchivePolicy.log.error("Planner smart view was not removed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
