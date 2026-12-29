import AppKit
import SwiftUI
import IsleCore
import OSLog

struct ReportTransfer {
    let document: Document
    let source: ReportSourceStamp
    let requiresOmni: Bool

    @MainActor func check(store: PlanStore, shelves: [Shelf], enabled: Bool, needsRefresh: Bool) throws {
        guard zone == TimeZone.current.identifier, !requiresOmni || (enabled && !needsRefresh) else {
            throw PlanReport.Format.stale
        }
        try source.check(store: store, shelves: shelves)
    }
    let zone = TimeZone.current.identifier
    var automatic = true
}

enum ReportTransferUI {
    static let retry = "重新打开报告笔记"
}

enum PlanDialog: Identifiable {
    case move(GanttMove, project: String)
    case weekOmniMove(WeekDragProposal)
    case dayOmniTime(DayTimelineTimeProposal)
    case quadrantSettings(PlanQuadrantPage, createGroup: Bool)
    case quadrantMove(PlanQuadrantMove, OmniEditDraft)
    case inbox(OmniInboxQueue)
    case dayMorning
    case dayEvening
    case todayClosing(Date)
    case taskProgress(PlanProgressRequest)
    case smartBatch(SmartBatchInput)
    case creation(PlanCreationRequest)
    case editor(PlanItem, PlanItem?)
    case omni(OmniEditDraft)
    case settings(PlanTagTree)
    case groups([PlanBucket])
    case customer
    case workScope(PlanWorkScope.Input, readOnly: Bool = false)
    case report(PlanProjection, PlanRequest, PlanGroup)
    case workload(WorkloadInput)
    case projectProgress
    case delivery(DeliveryInput, ReportJournal?)
    case period(WorkWeekInput, ReportContext, ReportJournal?)
    case resumeReview(ReviewInput)
    case drafts
    case focusJotRecovery
    case resumeDay(WorkDayInput, ReportJournal)
    case resumeWeek(WorkWeekInput, ReportJournal)
    case workDay(WorkDayInput)
    case workWeek(WorkWeekInput)
    case week(Date)
    case syncDetails
    case perspectives
    case execution(OmniCustomerScope?)
    case projectTemplate(OmniCustomerScope?)
    case taskPaper
    case sop(OmniCustomerScope?)
    case sopRecovery(OmniCustomerScope?)
    case materialReview(OmniCustomerScope?)

    var id: String {
        switch self {
        case .move(let move, _): move.id.uuidString
        case .weekOmniMove(let proposal): "week-omni-move-" + proposal.id.uuidString
        case .dayOmniTime(let proposal): "day-omni-time-" + proposal.id.uuidString
        case .quadrantSettings(let page, _): "quadrant-settings-" + page.input.request.version.uuidString
        case .quadrantMove(let move, _): "quadrant-move-" + move.item.id.uuidString
        case .inbox(let queue): queue.id.uuidString
        case .dayMorning: "day-morning"
        case .dayEvening, .todayClosing: "day-evening"
        case .taskProgress(let request): request.id.uuidString
        case .smartBatch(let input): input.id.uuidString
        case .creation(let request): request.id.uuidString
        case .editor(let item, _): "plan-editor-" + item.id.uuidString
        case .omni(let draft): "omni-editor-" + (draft.id ?? draft.values.parentID ?? draft.version.uuidString)
        case .settings: "plan-settings"
        case .groups: "plan-filter"
        case .customer: CustomerUI.title
        case .workScope(let input, _): input.id.uuidString
        case .report: "plan-report"
        case .workload(let input): input.id.uuidString
        case .projectProgress: ProjectProgressEntry.title
        case .delivery: DeliveryUI.title
        case .period: PeriodUI.entry
        case .resumeReview(let input): input.id.uuidString
        case .focusJotRecovery: FocusPolicy.recoverJots
        case .drafts: ReportDraftUI.title
        case .resumeDay(_, let book), .resumeWeek(_, let book): book.id.uuidString
        case .workDay: WorkDayUI.dialog
        case .workWeek: WorkWeekUI.dialog
        case .week: "week-center"
        case .syncDetails: "omni-sync-details"
        case .execution: ExecutionPicker.title
        case .perspectives: OmniPerspectiveUI.title
        case .projectTemplate: ProjectTemplateSheet.UI.title
        case .taskPaper: TaskPaperSheet.UI.title
        case .sop: SOPPreviewSheet.UI.title
        case .sopRecovery: SOPRecoverySheet.UI.title
        case .materialReview: MaterialReviewUI.title
        }
    }
}

extension PlanCenter {
    @ViewBuilder func sheet(_ active: PlanDialog) -> some View {
        switch active {
        case .move(let change, let project):
            GanttMoveSheet(model: model, change: change, project: project, anchor: ganttAnchor,
                           filter: filter, projects: ganttContext?.selection.projects ?? [], visibility: ganttHidden,
                           writer: completionWriter, reader: completionReader) { outcome in
                dialog = nil
                switch outcome {
                case .local, .synced:
                    createdID = change.item.id
                    feedback = outcome == .synced ? PlanCreationUI.synced : GanttMoveUI.saved
                case .unknown(let message):
                    problem = message
                }
            }
        case .weekOmniMove(let proposal):
            let canWrite = model.omniEnabled && store.catalog?.supportsWriting == true && !sync.requiresRefresh
            WeekOmniMoveSheet(proposal: proposal, canWriteRemote: canWrite, onLocal: { reason in
                dialog = nil
                commitQuickMove(proposal, reason: reason)
            }, onRemote: {
                dialog = nil
                openRemoteWeekMove(proposal)
            })
        case .dayOmniTime(let proposal):
            let canWrite = model.omniEnabled && store.catalog?.supportsWriting == true && !sync.requiresRefresh
            DayOmniTimeBlockSheet(proposal: proposal, canWriteRemote: canWrite, onLocal: {
                dialog = nil
                commitLocalTimeBlock(proposal)
            }, onRemote: { syncDuration in
                dialog = nil
                openRemoteTimeBlock(proposal, syncDuration: syncDuration)
            })
        case .quadrantSettings(let page, let createGroup):
            quadrantSettings(page, createGroup: createGroup)
        case .quadrantMove(let move, let draft):
            quadrantConfirmation(move, draft: draft)
        case .inbox(let queue):
            OmniInboxSheet(model: model, queue: queue)
        case .dayMorning:
            DayMorningSheet(model: model, store: store, today: filter.focus, filter: filter,
                            busy: busySpans) { msg in
                dialog = nil
                feedback = msg
            }
        case .smartBatch(let input):
            SmartBatchPanel(model: model, store: store, input: input, cancel: { dialog = nil }) { message in
                dialog = nil
                feedback = message
            }.id(input.id)
        case .taskProgress(let progress):
            progressEditor(progress, dialogID: active.id)
        case .todayClosing(let today):
            DayEveningSheet(model: model, store: store, today: today,
                            filter: PlanFilter(scope: .day, focus: today), personal: true,
                            canOpenWorkDay: false, openWorkDayReport: {}) { msg in
                dialog = nil
                feedback = msg
            }
        case .dayEvening:
            let canReport = model.omniEnabled && store.catalog != nil && store.lastSync != nil && !sync.requiresRefresh
            DayEveningSheet(model: model, store: store, today: filter.focus, filter: filter,
                            canOpenWorkDay: canReport, openWorkDayReport: {
                showWorkDay(OmniTodayIndex.Filter(customer: filter.customer))
            }) { msg in
                dialog = nil
                feedback = msg
            }
        case .creation(let input):
            PlanCreationView(model: model, request: input, finish: finishCreation)
                .environment(\.planInsertion, insertionAction).id(input.id)
        case let .editor(item, old):
            PlanEditor(model: model, item: item, original: old, write: compose, navigate: { inspect($0, from: active) }) { saved in
                dialog = nil
                guard let saved else { feedback = "已移除本机计划。"; return }
                if old == nil { finishCreation(saved, nil); return }
                if viewingCalendar, filter.customer?.sources == .omni, saved.origin != .omniFocus {
                    feedback = CustomerUI.localSaved
                    return
                }
                if viewingCalendar, filter.customer?.sources == .all {
                    do {
                        var destination = filter
                        guard try destination.revealCreated(saved, catalog: store.catalog, items: store.items,
                                                            preferences: store.preferences) else {
                            feedback = PlanCreationUI.outside
                            return
                        }
                        if old?.planned != saved.planned { filter = destination }
                    } catch { feedback = PlanCreationUI.unlocated; return }
                } else if viewingCalendar && old?.planned != saved.planned {
                    filter.revealSchedule(of: saved, catalog: model.omniEnabled ? store.catalog : nil, items: store.items)
                }
                if saved.origin == .omniFocus, old?.key != saved.key {
                    feedback = saved.key == nil ? Layout.unlinked : Layout.linked
                } else {
                    feedback = "已保存到本机计划。"
                }
            }.environment(\.planInsertion, insertionAction).id(item.id)
        case .omni(let draft):
            OmniTaskEditor(model: model, draft: draft) { outcome in
                dialog = nil
                switch outcome {
                case .saved(let item):
                    if draft.id == nil { finishCreation(item, nil); return }
                    let moved = draft.before?.parentID != item.remoteID.flatMap { store.catalog?.parents[$0] }
                    if viewingProjects && (draft.before?.projectID != item.project?.id || moved) {
                        revealTask = item.id
                    } else if viewingCalendar && (moved || draft.before?.planned != item.remoteID.flatMap({ store.catalog?.plannedDates?[$0] })) {
                        filter.source = nil
                        filter.revealSchedule(of: item, catalog: store.catalog, items: store.items)
                    }
                    feedback = PlanCreationUI.synced
                case .needsRefresh(let message):
                    problem = message
                }
            }.environment(\.planInsertion, insertionAction).id(draft.version)
        case .settings(let tree):
            PlanTagSettings(store: store, tree: tree)
        case .workScope(let input, let readOnly):
            PlanWorkScopeSheet(input: input, current: currentWork(input), readOnly: readOnly) { preview in
                guard !readOnly else { throw PlanWorkScope.stale }
                guard !importing, !writes.busy else { throw OmniWritePolicy.busy }
                workUndo = try input.apply(preview, to: store, omniEnabled: model.omniEnabled,
                                           hidden: ganttHidden, gantt: ganttContext)
                feedback = Layout.Work.saved
            }
        case .groups(let buckets):
            PlanGroupChooser(group: group, buckets: buckets, selected: $filter.selected)
        case .customer:
            OmniCustomerSheet(store: store, current: activeCustomer) { scope in
                setCustomer(scope)
                dialog = nil
            }
        case .projectProgress:
            PlanProjectProgressView(store: store, filter: filter, omniEnabled: model.omniEnabled) {
                inspect($0, from: active)
            }
        case .workload(let input):
            WorkloadSheet(store: store, input: input, size: size) { inspect($0, from: active) }
        case .week(let date):
            WeekCenter(model: model, focus: date, onNote: acceptReportDraft)
        case .sopRecovery(let customer):
            SOPRecoverySheet(model: model, customer: customer, writer: completionWriter, reader: completionReader)
        case .projectTemplate(let customer): ProjectTemplateSheet(model: model, customer: customer)
        case .taskPaper: TaskPaperSheet()
        case .sop(let customer):
            SOPPreviewSheet(model: model, customer: customer, writer: completionWriter, reader: completionReader)
        case .materialReview(let customer):
            MaterialReviewSheet(model: model, customer: customer)
        case .execution(let customer):
            ExecutionPicker(model: model, store: store, customer: customer)
        case .perspectives:
            OmniPerspectiveSheet(model: model, customer: materialCustomer, finishPlan: finishForCompanion)
        case .syncDetails:
            OmniSyncDetailView(model: model) { id in
                dialog = nil
                locate(id)
            }
        case let .report(snapshot, input, grouping):
            PlanReportSheet(model: model, page: snapshot, filter: input.filter, group: grouping,
                            version: input.version, onNote: acceptReportDraft)
        case let .delivery(input, book):
            DeliverySheet(model: model, input: input, book: book, onNote: acceptReportDraft)
        case let .period(input, scope, book):
            PeriodSheet(model: model, input: .work(input), scope: scope, book: book, onNote: acceptReportDraft)
        case .resumeReview(let input):
            WeekCenter(model: model, focus: input.context.date, review: input, onNote: acceptReportDraft)
        case .focusJotRecovery: FocusJotRecoverySheet(model: model)
        case .drafts:
            ReportBrowser(model: model, sync: sync) { dialog = $0 }
        case let .resumeDay(input, book):
            PlanReportSheet(model: model, workDay: input, book: book, onNote: acceptReportDraft)
        case let .resumeWeek(input, book):
            PlanReportSheet(model: model, workWeek: input, book: book, onNote: acceptReportDraft)
        case .workDay(let input):
            PlanReportSheet(model: model, workDay: input, onNote: acceptReportDraft)
        case .workWeek(let input):
            PlanReportSheet(model: model, workWeek: input, onNote: acceptReportDraft)
        }
    }

    func openDelivery(_ filter: OmniTodayIndex.Filter) {
        guard dialog == nil, !importing, !writes.busy, model.omniEnabled, !sync.requiresRefresh else { return }
        do {
            let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now), filter: filter)
            dialog = .delivery(try DeliveryInput(store: store, shelves: model.shelves, context: context), nil)
        } catch { problem = error.localizedDescription }
    }

    private func acceptReportDraft(_ draft: ReportTransfer) {
        reportDraft = draft
        dialog = nil
    }

    func openReportDraft() {
        guard let transfer = reportDraft, dialog == nil else { return }
        reportDraft?.automatic = false
        let draft = transfer.document
        do {
            try transfer.check(store: store, shelves: model.shelves, enabled: model.omniEnabled,
                               needsRefresh: sync.requiresRefresh)
        } catch {
            problem = PlanReport.Format.stale.localizedDescription
            return
        }
        guard model.presentingPlanner, model.canSwitchEditor,
              let personal = model.writable.first(where: { $0.mode == .local }) else {
            problem = Layout.noteUnavailable
            return
        }
        model.openEditor(personal.library, draft, [])
        if model.editor(for: EntryKey(library: personal.id, document: draft.id)) != nil {
            reportDraft = nil
        } else {
            problem = Layout.noteUnavailable
        }
    }
}
