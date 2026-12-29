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

private enum SmartPartAction {
    static let reason = "智能分段排期"
}

extension PlanCenter {
    var inspectorScope: PlanInspectorScope {
        PlanInspectorScope(filter: filter, group: group, work: store.preferences.workScope,
                           todayFilter: todayFilter, todayScope: todayScope, folder: projectEntry,
                           sources: projectSources, gantt: ganttContext)
    }

    /// These dialogs own a verified task link. A stale callback from an
    /// earlier presentation must never dismiss a newer sheet or replace its draft.
    func inspect(_ item: PlanItem, from sheet: PlanDialog) {
        guard dialog?.id == sheet.id, !entering, !importing, !writes.busy, !inspector.dirty,
              store.issue == nil, store.items.contains(item) else { return }
        switch sheet {
        case .editor, .workload, .projectProgress:
            dialog = nil
            clearFeedback()
            inspector.open(item, model: model)
        default:
            return
        }
    }

    var split: PlannerSplit {
        PlannerSplit(width: size.width, inspecting: inspector.item != nil, calendar: viewingCalendar)
    }

    var plannerWorkWidth: CGFloat { split.contentWidth }
    var scrollsWeek: Bool { viewingCalendar && filter.scope == .week && split.scrolls }

    @ViewBuilder var inspectorPane: some View {
        if inspector.item != nil {
            PlanTaskInspector(
                model: model, state: inspector,
                more: { dialog = .editor($0, $0) }, write: compose,
                saved: { item in
                    clearFeedback()
                    if viewingCalendar {
                        focusedTaskID = nil
                        createdID = item.id
                    }
                },
                suggest: suggestSchedule,
                estimateFilter: viewingCalendar || viewingTaskBoard || viewingQuadrants ? filter : nil,
                progressArrange: { item in
                    afterProgress = ProgressFollowUp(destination: .schedule, item: item,
                                                     version: store.generation, section: section)
                    followProgress()
                }
            )
            .frame(width: PlanTaskInspector.width)
            .frame(maxHeight: .infinity)
            .background(Ink.sheet)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                Rectangle().fill(Ink.edge).frame(width: MistLayout.separator).allowsHitTesting(false)
            }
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
        guard proposal.version == store.generation, proposal.item.isUnfinished, !entering, !inspector.dirty,
              dialog == nil, !importing, !writes.busy, !calendarSync.busy, store.issue == nil,
              store.items.contains(proposal.item), proposal.partZone == .current else {
            problem = PlanArchivePolicy.stale.message
            return
        }
        if let id = proposal.partID {
            guard let part = proposal.item.scheduleParts?.first(where: { $0.id == id })
            else { problem = PlanArchivePolicy.stale.message; return }
            if proposal.item.schedulePinned == true || part.schedulePinned == true {
                edit(proposal.item)
                return
            }
            perform { smartSlot = try GridPartEdit.alternative(proposal) }
            return
        }
        smartSlot = SmartSlotRequest(item: proposal.item, day: proposal.targetDay, version: proposal.version,
                                     minutes: proposal.targetEstimatedMinutes, after: proposal.targetClock)
    }

    @ViewBuilder func smartSlotPanel(_ suggestion: SmartSlotRequest) -> some View {
        if let partID = suggestion.partID {
            if let draft = try? GridPartEdit.draft(for: suggestion, settings: store.preferences.effectiveCapacity) {
                SegmentRescheduleSheet(store: store, omniEnabled: model.omniEnabled, saved: { saved in
                    guard smartSlot?.id == suggestion.id else { return }
                    inspector.refresh(model: model)
                    createdID = saved.id
                }, draft: draft, target: partID)
            } else {
                VStack(spacing: MistLayout.interval) {
                    Text(PlanArchivePolicy.stale.message)
                    Button(Layout.cancel) { smartSlot = nil }
                }.padding(Layout.margin)
            }
        } else {
            singleSlotPanel(suggestion)
        }
    }

    private func singleSlotPanel(_ suggestion: SmartSlotRequest) -> some View {
        SmartSlotPanel(store: store, request: suggestion, omniEnabled: model.omniEnabled, isCurrent: {
            smartSlot?.id == suggestion.id && suggestion.version == store.generation && !inspector.dirty &&
                !importing && !writes.busy && !calendarSync.busy && store.issue == nil &&
                (suggestion.item.origin != .omniFocus || (model.omniEnabled && !sync.requiresRefresh))
        }, cancel: { smartSlot = nil }, commit: { proposal in
            guard smartSlot?.id == suggestion.id, proposal.item == suggestion.item else { return }
            smartSlot = nil
            handleTimeBlockProposal(proposal)
        }, commitParts: { updated, lags in
            guard smartSlot?.id == suggestion.id else { return }
            smartSlot = nil
            perform {
                guard suggestion.zone == .current, suggestion.version == store.generation,
                      updated.id == suggestion.item.id, let parts = updated.scheduleParts,
                      !inspector.dirty, !importing, !writes.busy, !calendarSync.busy else {
                    throw PlanArchivePolicy.stale
                }
                let saved = try store.saveScheduleParts(parts, for: suggestion.item, version: suggestion.version,
                                                       reason: SmartPartAction.reason, estimate: updated.estimatedMinutes,
                                                       checking: lags)
                inspector.refresh(model: model)
                createdID = saved.id
            }
        })
    }
}
