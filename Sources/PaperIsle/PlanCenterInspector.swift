import SwiftUI
import IsleCore
import OSLog

/// Keep the inspector bound to the visible scope, independent of background refreshes.
struct PlanInspectorScope: Equatable {
    let filter: PlanFilter
    let group: PlanGroup
    let work: PlanWorkScope
    let todayFilter: OmniTodayIndex.Filter
    let todayScope: OmniTodayScope
    let folder: String?
    let sources: CustomerSources
    let gantt: PlanWorkScope.GanttContext?
}

extension PlanCenter {
    var inspectorScope: PlanInspectorScope {
        PlanInspectorScope(filter: filter, group: group, work: store.preferences.workScope,
                           todayFilter: todayFilter, todayScope: todayScope, folder: projectEntry,
                           sources: projectSources, gantt: ganttContext)
    }

    /// These two dialogs own a verified task link. A stale callback from an
    /// earlier presentation must never dismiss a newer sheet or replace its draft.
    func inspect(_ item: PlanItem, from sheet: PlanDialog) {
        guard dialog?.id == sheet.id, !entering, !importing, !writes.busy, !inspector.dirty,
              store.issue == nil, store.items.contains(item) else { return }
        switch sheet {
        case .editor, .workload:
            dialog = nil
            clearFeedback()
            inspector.open(item, model: model)
        default:
            return
        }
    }

    // Avoid rebuilding the planner (and losing scroll state) when the selection changes.
    // Split the workspace only if the remaining pane can fit the standard planner.
    var inspectorInset: CGFloat {
        guard inspector.item != nil, size.width >= Layout.min.width + PlanTaskInspector.width else { return .zero }
        return PlanTaskInspector.width
    }

    var plannerWorkWidth: CGFloat { size.width - inspectorInset }

    @ViewBuilder var inspectorPane: some View {
        if inspector.item != nil {
            PlanTaskInspector(
                model: model, state: inspector, focus: startFocus,
                more: { dialog = .editor($0, $0) }, write: compose,
                saved: { item in
                    clearFeedback()
                    if viewingCalendar {
                        focusedTaskID = nil
                        createdID = item.id
                    }
                },
                suggest: suggestSchedule
            )
            .frame(width: PlanTaskInspector.width)
            .frame(maxHeight: .infinity)
            .background(Ink.sheet)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) { Divider() }
            .disabled(entering || importing || writes.busy || pendingTimeCheck != nil)
        }
    }

    private func suggestSchedule(_ item: PlanItem) {
        guard item.isUnfinished, store.items.contains(item), !inspector.dirty, dialog == nil else {
            problem = PlanArchivePolicy.stale.message
            return
        }
        let anchor = viewingCalendar && filter.scope != .unscheduled ? filter.focus : (item.planned ?? .now)
        smartSlot = SmartSlotRequest(item: item, day: anchor, version: store.generation)
    }

    func suggestAlternative(_ proposal: DayTimelineTimeProposal) {
        guard proposal.version == store.generation, proposal.item.isUnfinished else {
            problem = PlanArchivePolicy.stale.message
            return
        }
        smartSlot = SmartSlotRequest(item: proposal.item, day: proposal.targetDay, version: proposal.version,
                                     minutes: proposal.targetEstimatedMinutes, after: proposal.targetClock)
    }

    func smartSlotPanel(_ suggestion: SmartSlotRequest) -> some View {
        SmartSlotPanel(store: store, request: suggestion, omniEnabled: model.omniEnabled, isCurrent: {
            smartSlot?.id == suggestion.id && suggestion.version == store.generation && !inspector.dirty &&
                !importing && !writes.busy && !calendarSync.busy && store.issue == nil &&
                (suggestion.item.origin != .omniFocus || (model.omniEnabled && !sync.requiresRefresh))
        }, cancel: { smartSlot = nil }, commit: { proposal in
            guard smartSlot?.id == suggestion.id, proposal.item == suggestion.item else { return }
            smartSlot = nil
            handleTimeBlockProposal(proposal)
        })
    }
}
