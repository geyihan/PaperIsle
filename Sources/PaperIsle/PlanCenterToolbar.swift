import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    private var sectionTitle: String {
        if viewingGoals { return GoalsUI.fullTitle }
        if viewingTaskBoard { return TaskBoardUI.title }
        if viewingQuadrants { return PlanQuadrantUI.title }
        if viewingGantt { return GanttUI.title }
        if viewingToday { return activeCustomer == nil || todayFilter.sources == .all ? OmniTodayUI.shortTitle : OmniTodayUI.title }
        return projectEntry == nil ? Layout.projectTitle : CustomerUI.workspace
    }

    private var goalsButton: some View {
        Button {
            guard !importing, !writes.busy, store.issue == nil, dialog == nil else { return }
            clearFeedback()
            section = .goals
        } label: {
            Label(GoalsUI.title, systemImage: GoalsUI.icon)
        }
        .keyboardShortcut(GoalsUI.key, modifiers: [.command, .option])
        .help(GoalsUI.shortcut)
    }

    private var taskBoardButton: some View {
        Button {
            guard !importing, !writes.busy, store.issue == nil, dialog == nil else { return }
            clearFeedback()
            section = .taskBoard
        } label: {
            Label(TaskBoardUI.title, systemImage: TaskBoardUI.icon)
        }
        .keyboardShortcut(TaskBoardUI.key, modifiers: [.command, .option])
        .help(TaskBoardUI.shortcut)
    }

    var projectHeader: some View {
        HStack(spacing: Layout.gap) {
            if !embedded || viewingGantt || viewingProjects {
                Button {
                    guard !model.planner.planWrites.busy else { return }
                    section = .calendar
                    clearFeedback()
                } label: {
                    Label(Layout.back, systemImage: Layout.backIcon).navigationTarget()
                }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .disabled(model.planner.planWrites.busy)
                Divider().frame(height: Layout.Plain.compactTitle)
            }
            Text(sectionTitle)
                .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if viewingProjects, projectEntry != nil { workloadButton }
            workButton
            if viewingToday || viewingGantt || viewingQuadrants || viewingTaskBoard { folderButton }
            if (viewingGantt || viewingQuadrants || viewingTaskBoard || viewingToday) && filter.customer == nil { sourceMenu }
            if viewingToday {
                let external = activeCustomer != nil || filter.source == .omniFocus
                let markdown = activeCustomer == nil && filter.source == .markdown
                Button { createToday(detailed: false) } label: {
                    Label(markdown ? OmniTodayUI.addLocal : OmniTodayUI.newTask, systemImage: OmniTodayUI.add)
                }
                .disabled(importing || store.issue != nil || (external &&
                    (!model.omniEnabled || store.catalog?.supportsWriting != true || sync.requiresRefresh)))
                .help(external ? (activeCustomer == nil ? OmniTodayUI.createHint : PlanCreationUI.chooseWithin)
                    : (markdown ? OmniTodayUI.markdownCreation : OmniTodayUI.localCreation))
                .contextMenu {
                    Button(InlinePlanUI.detail) { createToday(detailed: true) }
                }
                .themedPrimary()
            }
            smartViewMenu
            if !embedded {
                if plain { closeButton.paperAction(primary: false) } else { closeButton }
            }
        }
        .padding(.horizontal, Layout.margin).frame(height: Layout.topHeight).background(Ink.sheet)
    }

    private func createToday(detailed: Bool) {
        guard viewingToday, canMutatePlanner, !importing, !writes.busy, store.issue == nil else { return }
        if activeCustomer != nil || filter.source == .omniFocus {
            guard model.omniEnabled, store.catalog?.supportsWriting == true, !sync.requiresRefresh else { return }
            compose(todayFilter.newTask(at: .now), detailed: detailed)
        } else {
            create(todayFilter.localRequest(version: store.generation, at: .now), detailed: detailed)
        }
    }

    func showTodayTimeline() {
        guard viewingToday, !importing, !writes.busy, !inspector.dirty, dialog == nil else { return }
        clearFeedback()
        section = .calendar
        filter.scope = .day
        showDayTimeline(PlanPolicy.calendar.startOfDay(for: .now))
    }

    func manageWork() {
        clearFeedback()
        dialog = .workScope(.init(store: store, omniEnabled: model.omniEnabled,
                                  hidden: ganttHidden, gantt: ganttContext))
    }

    func currentWork(_ input: PlanWorkScope.Input) -> Bool {
        input.isCurrent(store: store, omniEnabled: model.omniEnabled, hidden: ganttHidden, gantt: ganttContext)
    }

    func ganttWork(_ action: GanttWorkAction, id: String, listing: GanttListing, version: UUID) {
        guard viewingGantt, dialog == nil, pendingFolder == nil, !confirmSync, !confirmClear else { return }
        perform {
            guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
            guard store.generation == version, store.issue == nil else { throw PlanWorkScope.stale }
            let proposal = try action.proposal(for: id, in: listing, initial: store.preferences.workScope)
            let input = PlanWorkScope.Input(store: store, omniEnabled: model.omniEnabled, hidden: ganttHidden,
                                            gantt: ganttContext, proposed: proposal.draft)
            if let folderID = proposal.confirmFolder {
                guard model.omniEnabled, let folder = store.catalog?.folders.first(where: { $0.id == folderID })
                else { throw PlanWorkScope.unavailable }
                pendingFolder = (input, folder)
            } else {
                dialog = .workScope(input, readOnly: action == .preview)
            }
            PlanArchivePolicy.log.info("Gantt work scope requested, folder=\(action == .folder), readOnly=\(action == .preview)")
        }
    }

    private var workButton: some View {
        let active = store.preferences.workScope.active
        let title = active ? Layout.Work.active : Layout.Work.title
        let symbol = active ? Layout.Work.selectedIcon : Layout.Work.icon
        return Button(action: manageWork) {
            ViewThatFits(in: .horizontal) {
                if !compactHeader || !viewingCalendar {
                    Label(Layout.Work.title, systemImage: symbol).fixedSize()
                }
                Image(systemName: symbol)
            }.navigationTarget()
        }
        .buttonStyle(.plain).foregroundStyle(active ? Ink.accent : Ink.secondary)
        .accessibilityLabel(title).help(title + PlanReport.Format.separator + Layout.Work.hint)
        .disabled(importing || writes.busy || store.issue != nil)
    }

    func restoreWork() {
        guard let undo = workUndo, !importing, !writes.busy else { return }
        perform {
            do {
                try undo.restore(in: store)
                workUndo = nil
                feedback = Layout.Work.restored
            } catch {
                workUndo = nil
                PlanArchivePolicy.log.warning("Rejected work scope undo")
                throw error
            }
        }
    }

    @ViewBuilder private var folderButton: some View {
        if model.omniEnabled && store.catalog != nil && activeCustomer == nil {
            Button { dialog = .customer } label: {
                if compactHeader && viewingCalendar { Image(systemName: CustomerUI.icon).navigationTarget() }
                else { Label(CustomerUI.title, systemImage: CustomerUI.icon).navigationTarget() }
            }
            .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
            .accessibilityLabel(CustomerUI.title).help(CustomerUI.title + PlanReport.Format.separator + CustomerUI.views)
            .disabled(importing || store.issue != nil)
        }
    }

    var header: some View {
        HStack(spacing: MistLayout.gap) {
            if plain {
                Text(PlanPolicy.groupLabel)
                    .font(.system(size: compact ? Layout.Plain.compactTitle : Layout.Plain.title, weight: .semibold))
                    .fixedSize().accessibilityAddTraits(.isHeader)
            } else {
                Label(PlanPolicy.groupLabel, systemImage: PlanPolicy.symbol)
                    .font(.title3.weight(.semibold)).fixedSize()
                if !compactHeader { Spacer(minLength: .zero) }
            }
            if filter.scope != .unscheduled {
                if plain {
                    period
                    returnToDate.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                } else {
                    period.padding(.horizontal, MistLayout.buttonInset).mistCapsule()
                    returnToDate.controlSize(.large)
                }
            }
            Spacer(minLength: .zero)
            workButton
            folderButton
            Picker("计划视图", selection: $filter.scope) {
                ForEach(PlanScope.allCases) { Text($0.rawValue).tag($0) }
            }.navigationSegments()
                .frame(width: compactHeader ? Layout.compactPicker : Layout.pickerWidth)
            smartViewMenu
            Group {
                if compactHeader {
                    Menu {
                        if goalsEntryVisible { goalsButton }
                        taskBoardButton
                        Button(PlanQuadrantUI.title, action: openQuadrants)
                            .keyboardShortcut(PlanQuadrantUI.key, modifiers: [.command, .option])
                        Button(GanttUI.title) { clearFeedback(); section = .gantt }
                    } label: { Image(systemName: PlanQuadrantUI.icon) }
                    .fixedSize().help(TaskBoardUI.views).accessibilityLabel(TaskBoardUI.views)
                } else {
                    if goalsEntryVisible {
                        goalsButton.fixedSize()
                    }
                    taskBoardButton.labelStyle(.iconOnly).fixedSize()
                    Button(action: openQuadrants) {
                        Label(PlanQuadrantUI.title, systemImage: PlanQuadrantUI.icon)
                    }.help(PlanQuadrantUI.shortcut).fixedSize()
                        .keyboardShortcut(PlanQuadrantUI.key, modifiers: [.command, .option])
                    Button { clearFeedback(); section = .gantt } label: {
                        Label(GanttUI.title, systemImage: GanttUI.icon)
                    }.help(GanttUI.title).fixedSize()
                }
            }
            .controlSize(.large).disabled(importing || store.issue != nil)
            if plain {
                createButton.paperAction().fixedSize()
                if !embedded { closeButton.paperAction(primary: false).fixedSize() }
            } else {
                createButton.buttonStyle(.borderedProminent).controlSize(.large)
                if !embedded { closeButton.controlSize(.large) }
            }
        }
        .padding(.horizontal, Layout.margin)
        .frame(height: Layout.topHeight)
        .background {
            if plain { Ink.sheet }
            else { LinearGradient(colors: [Ink.sidebar, Ink.chrome, Ink.paper], startPoint: .topLeading, endPoint: .bottomTrailing) }
        }
        .onChange(of: filter.scope) { _, _ in
            filter.reviewDay = false
            weekBreakdown = nil
            if createdID == nil { clearFeedback() }
        }
        .onChange(of: filter.focus) { _, _ in if createdID == nil { clearFeedback() } }
    }

    private var shortPeriod: String {
        let cal = Layout.calendar
        func date(_ date: Date, year: Bool) -> String {
            let components: [Calendar.Component] = year ? [.year, .month, .day] : [.month, .day]
            return components.map { String(cal.component($0, from: date)) }.joined(separator: Layout.dateSeparator)
        }
        switch filter.scope {
        case .month, .unscheduled: return filter.title
        case .day: return date(filter.focus, year: true)
        case .week, .review:
            if filter.isDailyReview { return date(filter.focus, year: true) }
            let first = filter.interval.start
            guard let last = cal.date(byAdding: .day, value: Layout.previousDay, to: filter.interval.end) else {
                return filter.title
            }
            let cross = !cal.isDate(first, equalTo: last, toGranularity: .year)
            return date(first, year: cross || !cal.isDate(first, equalTo: .now, toGranularity: .year))
                + Layout.rangeSeparator + date(last, year: cross)
        }
    }

    private var period: some View {
        HStack(spacing: MistLayout.compact) {
            IconButton("chevron.left", "上一时段") { shift(-1) }.disabled(filter.shifting(-1) == nil)
            ViewThatFits(in: .horizontal) {
                Text(filter.title).fixedSize()
                Text(shortPeriod).fixedSize()
                Text(shortPeriod.replacingOccurrences(of: Layout.rangeSeparator, with: "\n"))
                    .multilineTextAlignment(.center).lineLimit(Layout.periodLines)
            }.fontWeight(.medium)
                .minimumScaleFactor(plain ? Layout.Plain.periodScale : Layout.periodScale)
                .help(filter.title).accessibilityLabel(filter.title)
            IconButton("chevron.right", "下一时段") { shift(1) }.disabled(filter.shifting(1) == nil)
        }
    }

    @ViewBuilder private var returnToDate: some View {
        let review = filter.isDailyReview
        Button {
            if review { filter.reviewDay = false }
            else { filter.focus = Layout.calendar.startOfDay(for: .now) }
        } label: {
            let title = Text(review ? "整周" : "今天")
            if plain { title.navigationTarget() } else { title }
        }
        .help(review ? "返回整周复盘" : "回到今天")
    }

    private var createButton: some View {
        Button { add(filter.scope == .unscheduled ? nil : filter.focus) } label: {
            Label(PlanCreationUI.add, systemImage: OmniTodayUI.add)
        }
        .disabled(importing || store.issue != nil)
        .contextMenu {
            if supportsInline {
                Button(InlinePlanUI.detail) {
                    create(.init(version: store.generation, day: filter.scope == .unscheduled ? nil : filter.focus,
                                 filter: filter), detailed: true)
                }
            }
        }
    }

    private var closeButton: some View {
        HStack {
            if canReturnToCompanion { Button("返回伴侣") { returnToCompanion() } }
            Button("完成") {
                if inspector.item != nil { inspector.close() }
                else if !entering { dismiss() }
            }.keyboardShortcut(entering || inspector.item != nil ? nil : .cancelAction)
        }.disabled(model.planner.planWrites.busy)
    }
}
