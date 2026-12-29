import AppKit
import SwiftUI
import IsleCore
import OSLog

private enum WeekFilterHint {
    static let summary = "已按周概览筛选"
    static let restore = "再点选中项恢复"

    static func label(_ visible: Int?) -> String {
        guard let visible else { return summary }
        return "\(summary) · \(visible) 项"
    }
}

enum ProjectProgressEntry {
    static let title = "项目进度", icon = "chart.pie"
    static let help = "查看项目完成率、累计用时和所选周投入"
}

extension PlanCenter {
    private var progressButton: some View {
        Button {
            clearFeedback()
            dialog = .projectProgress
        } label: {
            Label(ProjectProgressEntry.title, systemImage: ProjectProgressEntry.icon)
        }.help(ProjectProgressEntry.help)
            .disabled(importing || writes.busy || store.issue != nil || inspector.dirty)
    }

    private var recentTasks: some View {
        PlanResumeButton(store: store, filter: progressFilter, omniEnabled: model.omniEnabled,
                         edit: edit, model: model, continueTask: resumeTask, record: openTaskProgress,
                         arrange: arrangeRecentTask, pending: sync.requiresRefresh,
                         today: viewingToday ? todayFilter : nil)
            .disabled(importing || writes.busy || entering || inspector.protectsInput ||
                      inspector.pending != nil || store.issue != nil || preparingProgress != nil)
    }

    @ViewBuilder private var sessionControls: some View {
        if compact || compactHeader {
            recentTasks.labelStyle(.iconOnly)
            progressButton.labelStyle(.iconOnly)
        } else {
            recentTasks
            progressButton
        }
    }

    var materialCustomer: OmniCustomerScope? {
        guard viewingProjects else { return activeCustomer }
        return projectEntry.map { OmniCustomerScope(folderID: $0, sources: projectSources) }
    }

    private var hintStamp: MaterialReviewStamp? {
        guard dialog == nil, !importing, !entering else { return nil }
        let stamp = MaterialReviewStamp(model, customer: materialCustomer)
        return stamp.ready ? stamp : nil
    }

    private var updateCount: Int {
        guard let materialHint, materialHint.stamp == hintStamp else { return .zero }
        return materialHint.count
    }

    private var reportPage: PlanProjection? {
        guard !importing, store.issue == nil, rendered == request, let result,
              result.stats.hasReportRows else { return nil }
        return result
    }

    private var cancellationVisibility: Binding<Bool> {
        Binding(get: { filter.showCancelled }, set: { visible in
            clearFeedback()
            if visible {
                onlyUnfinished = false
                weekBreakdown = nil
            }
            filter.showCancelled = visible
            PlanArchivePolicy.log.info("Calendar cancellation visibility changed, visible \(visible, privacy: .public)")
        })
    }

    private var cancellationAction: String? {
        guard store.issue == nil, filter.scope != .review, rendered == request, let result else { return nil }
        if filter.showCancelled { return Layout.hideCancelled }
        guard result.hiddenCancelled > .zero else { return nil }
        return Layout.revealCancelled(result.hiddenCancelled)
    }

    var workloadButton: some View {
        Button(action: showWorkload) {
            if viewingCalendar && compact && model.omniEnabled {
                Image(systemName: WorkloadUI.symbol)
            } else {
                Label(WorkloadUI.entry, systemImage: WorkloadUI.symbol)
            }
        }
        .fixedSize().accessibilityLabel(WorkloadUI.entry)
        .help(viewingProjects ? WorkloadUI.customerHelp : WorkloadUI.entryHelp)
        .disabled(importing || writes.busy || store.issue != nil)
    }

    private func showWorkload() {
        perform {
            guard !importing, !writes.busy, dialog == nil else { throw OmniWritePolicy.busy }
            let selection: PlanFilter
            if viewingProjects {
                guard let projectEntry else { throw OmniFolderIndex.unavailable }
                let customer = OmniCustomerScope(folderID: projectEntry, sources: projectSources)
                selection = PlanFilter(customer: customer)
            } else {
                guard viewingCalendar else { throw PlanArchivePolicy.stale }
                selection = filter
            }
            dialog = .workload(try WorkloadInput(store: store, filter: selection, omniEnabled: model.omniEnabled))
        }
    }

    private var reportButton: some View {
        Button {
            guard let snapshot = reportPage else { return }
            clearFeedback()
            dialog = .report(snapshot, request, group)
        } label: {
            Label(Layout.report, systemImage: Layout.reportIcon)
        }
        .fixedSize()
        .disabled(reportPage == nil)
        .help(reportPage == nil ? Layout.emptyReport : Layout.reportHint)
    }

    private var workReportButtons: some View {
        let ready = store.catalog != nil && store.lastSync != nil
        return Group {
            Button { showWorkDay(todayFilter) } label: {
                Label(WorkDayUI.entry, systemImage: Layout.reportIcon)
            }.help(ready && !sync.requiresRefresh ? WorkDayUI.entryHelp : WorkDayInput.unavailable.message)
            Menu {
                Button(WorkWeekUI.entry) { showWorkWeek(todayFilter) }
                Button(PeriodUI.month) { showPeriod(todayFilter) }
                Button(PeriodUI.quarter) { showPeriod(todayFilter, kind: .quarter) }
            } label: {
                Label(PeriodUI.reports, systemImage: WorkWeekUI.symbol)
            }.help(ready && !sync.requiresRefresh ? PeriodUI.hint : WorkWeekInput.unavailable.message)
        }
        .fixedSize()
        .disabled(!ready || importing || writes.busy || sync.requiresRefresh || store.issue != nil)
    }

    var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if model.omniEnabled && !viewingProjects {
                Button { showProjects(activeCustomer?.folderID) } label: {
                    Label(Layout.projects, systemImage: Layout.projectIcon)
                }.fixedSize().disabled(importing || store.issue != nil).help(Layout.projectTitle)
            }
            if viewingCalendar {
                Button { clearFeedback(); section = .today } label: {
                    Label(OmniTodayUI.shortTitle, systemImage: OmniTodayUI.icon)
                }.fixedSize().disabled(importing || store.issue != nil).help(OmniTodayUI.hint)
            }
            if completing {
                ProgressView().controlSize(.small)
                Text(OmniCompletionAccess.saving)
            } else if importing {
                ProgressView().controlSize(.small)
                Text("正在读取 OmniFocus…")
                Button("取消读取") {
                    sync.cancel()
                    feedback = "已取消读取，保留上次计划。" + (sync.paused ? Layout.refreshPaused : "")
                }
            } else if let problem {
                Text(problem).foregroundStyle(.red).lineLimit(2).help(problem)
            } else if let error = sync.failure {
                Text(error).foregroundStyle(.red).lineLimit(2).help(error)
            } else if let feedback {
                Text(feedback).foregroundStyle(Ink.accent).help(feedback)
            } else if sync.paused {
                Text(Layout.refreshPaused)
            } else if viewingProjects {
                Text(Layout.projectHint)
            } else if viewingTaskBoard {
                Text(TaskBoardUI.hint).lineLimit(1).help(TaskBoardUI.hint)
            } else if viewingQuadrants {
                Text(PlanQuadrantUI.hint).lineLimit(1).help(PlanQuadrantUI.hint)
            } else if viewingGantt {
                Text(GanttUI.hint).help(GanttUI.progressHint)
            } else if viewingToday {
                Text(activeCustomer == nil ? OmniTodayUI.footer : CustomerUI.todayHint)
                    .lineLimit(1).help(OmniTodayUI.hint)
            } else if filter.scope == .review {
                Text("按最初计划日复盘 · 任务详情保留改期日期与原因")
            } else if request.weekBreakdown != nil {
                let summary = WeekFilterHint.label(calendarPage?.visibleRows.count)
                let hint = summary + PlanCalendarLayout.separator + WeekFilterHint.restore
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: hint).fixedSize()
                    Text(verbatim: summary).help(hint)
                }
            } else if request.onlyUnfinished {
                Text(calendarPage?.unfinishedCount == .zero ? Layout.noUnfinished : Layout.unfinishedHint)
                    .lineLimit(1).help(Layout.unfinishedHelp)
            } else if let action = cancellationAction {
                Button(action) { cancellationVisibility.wrappedValue.toggle() }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).help(Layout.cancellationHelp)
                if !compact && !model.omniEnabled { Text(Layout.compactHint) }
            } else if filter.scope == .unscheduled {
                Text("没有计划日的任务 · 点标题排期，截止日期单独保留")
            } else if store.items.allSatisfy(\.missing) {
                Text(Layout.empty)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(Layout.calendarHint).fixedSize()
                    Text(Layout.compactHint).fixedSize()
                    Image(systemName: WorkloadUI.details).help(Layout.calendarHint).accessibilityLabel(Layout.calendarHint)
                }
            }
            Spacer(minLength: .zero)
            if viewingQuadrants || viewingTaskBoard, let undo = quadrantUndo, undo.version == store.generation {
                Button("撤销换标") {
                    perform {
                        try undo.restore(in: store)
                        quadrantUndo = nil
                        feedback = "已恢复原标签。"
                    }
                }.disabled(importing || writes.busy)
            }
            if workUndo?.version == store.generation {
                Button(action: restoreWork) {
                    ViewThatFits(in: .horizontal) {
                        Label(Layout.Work.undo, systemImage: Layout.Work.undoIcon).fixedSize()
                        Image(systemName: Layout.Work.undoIcon)
                    }
                }
                .accessibilityLabel(Layout.Work.undo).help(Layout.Work.undo)
                .disabled(importing || writes.busy || store.issue != nil)
            }
            if viewingToday, todayScope != .completed {
                if (compact || compactHeader) && model.omniEnabled { recentTasks.labelStyle(.iconOnly) }
                else { recentTasks }
            }
            if viewingToday, model.omniEnabled, activeCustomer != nil || filter.source == .omniFocus {
                workReportButtons
            }
            if model.omniEnabled {
                Button { dialog = .syncDetails } label: {
                    if let date = store.lastSync, !compact, !importing, !viewingCalendar || size.width > Layout.base.width {
                        Label(OmniSyncUI.shortTitle + OmniSyncUI.separator + date.formatted(TaskPanelLayout.date),
                              systemImage: OmniSyncUI.symbol)
                    } else {
                        Label(OmniSyncUI.shortTitle, systemImage: OmniSyncUI.symbol)
                    }
                }
                .buttonStyle(.plain).fixedSize().foregroundStyle(Ink.accent)
                .accessibilityLabel(OmniSyncUI.title)
                .help(OmniSyncUI.entryHint)
            }
            if viewingCalendar {
                sessionControls
                workloadButton
                if filter.customer == nil {
                    Button {
                        clearFeedback()
                        dialog = .week(filter.scope == .unscheduled ? Date.now : filter.focus)
                    } label: { Label(Layout.weekCenter, systemImage: Layout.weekSymbol) }
                    .fixedSize().help(Layout.weekHelp).disabled(importing || store.issue != nil)
                }
                if compact && model.omniEnabled {
                    reportButton.labelStyle(.iconOnly)
                } else { reportButton }
            }
            if model.omniEnabled {
                Button { confirmSync = true } label: {
                    Label(store.lastSync == nil ? Layout.read : Layout.refresh,
                          systemImage: model.extensions.refresh == .manual || sync.paused
                            ? "arrow.triangle.2.circlepath" : Layout.automaticSymbol)
                }.fixedSize().disabled(!sync.canStartManual || store.issue != nil)
            }
            Menu {
                if showsCalendarSync {
                    Button { openCalendarSync() } label: {
                        Label(CalendarSyncPolicy.manage, systemImage: CalendarSyncPolicy.icon)
                    }
                    .disabled(!canOpenCalendarSync)
                }
                if viewingCalendar { progressButton }
                Button(TaskPaperSheet.UI.title) { dialog = .taskPaper }
                Button(MaterialReviewUI.menu(updateCount)) { dialog = .materialReview(materialCustomer) }
                    .disabled(store.issue != nil || writes.busy || (model.omniEnabled && sync.requiresRefresh))
                if viewingCalendar || (viewingProjects && projectEntry != nil) {
                    Button(WorkloadUI.entry, action: showWorkload)
                        .disabled(importing || writes.busy || store.issue != nil)
                }
                Button(Layout.Work.title, action: manageWork)
                    .disabled(writes.busy || store.issue != nil)
                if workUndo?.version == store.generation {
                    Button(Layout.Work.undo, action: restoreWork)
                        .disabled(writes.busy || store.issue != nil)
                }
                Divider()
                if (viewingGantt || (viewingCalendar && filter.scope != .review)) && filter.customer?.sources != .all {
                    Toggle(PlanCreationUI.showOrigins, isOn: $showOrigins)
                }
                if viewingCalendar && filter.scope != .review && !request.onlyUnfinished {
                    Toggle(Layout.showCancelled, isOn: cancellationVisibility)
                        .help(Layout.cancellationHelp).disabled(store.issue != nil)
                    Divider()
                }
                if model.omniEnabled {
                    Button(OmniSyncUI.title) { dialog = .syncDetails }
                    Button(ExecutionPicker.title) { dialog = .execution(materialCustomer) }
                        .disabled(store.issue != nil || writes.busy || sync.reading != nil || sync.requiresRefresh)
                    Button(OmniPerspectiveUI.action) { dialog = .perspectives }
                        .disabled(store.issue != nil || writes.busy || sync.reading != nil || sync.requiresRefresh)
                        .help(OmniPerspectiveUI.help)
                    Button(ProjectTemplateSheet.UI.title) { dialog = .projectTemplate(materialCustomer) }
                        .disabled(store.issue != nil || writes.busy || sync.reading != nil ||
                                  sync.requiresRefresh || materialCustomer?.tagID != nil)
                    Button(SOPPreviewSheet.UI.title) { dialog = .sop(materialCustomer) }
                        .disabled(store.issue != nil || writes.busy || sync.reading != nil ||
                                  sync.requiresRefresh || materialCustomer?.tagID != nil)
                        .help(SOPPreviewSheet.UI.hint)
                    Button(SOPRecoverySheet.UI.title) { dialog = .sopRecovery(materialCustomer) }
                    if viewingToday || viewingCalendar {
                        Button(OmniTodayUI.newOther, action: createOmniTask)
                            .disabled(store.issue != nil || sync.requiresRefresh || store.catalog?.supportsWriting != true)
                            .help(activeCustomer == nil ? OmniTodayUI.createHint : PlanCreationUI.chooseWithin)
                    }
                }
                Button(FocusPolicy.recoverJots) { dialog = .focusJotRecovery }
                Button(ReportDraftUI.title) { dialog = .drafts }
                if reportDraft != nil {
                    Button(ReportTransferUI.retry) { openReportDraft() }
                }
                Button(OmniSyncUI.reload) { clearFeedback(); store.reload() }
                if model.omniEnabled {
                    let request = store.remoteCleanup
                    Button(request?.historyOnly == true ? Layout.Cleanup.historyMenu : Layout.Cleanup.copyMenu,
                           role: .destructive) { pendingClear = request }
                        .disabled(request == nil || writes.busy)
                }
            } label: {
                Image(systemName: updateCount > .zero ? "ellipsis.circle.fill" : "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("计划数据管理").disabled(importing)
            .help(updateCount > .zero ? "资料更新 · \(updateCount) 条关联" : "计划数据管理")
            .task(id: hintStamp) { [stamp = hintStamp] in
                materialHint = nil
                guard let stamp, let review = try? await MaterialReviewSession.load(model, stamp: stamp, hintOnly: true),
                      !Task.isCancelled, stamp == hintStamp else { return }
                materialHint = (stamp, review.page.changed.count)
            }
        }.font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
            .padding(.horizontal, Layout.margin).frame(height: Layout.footer).background(plain ? Ink.sheet : Ink.paper)
    }
}
