import SwiftUI
import IsleCore
import OSLog

/// The board only requests an operation. PlanCenter owns all dialogs and
/// reuses the same write, verification and undo paths as the other views.
@MainActor
struct PlannerBoardActions {
    let session: PlannerBoardSession
    let request: PlanRequest
    let pending: Bool
    let toggle: (PlanItem) -> Void
    let continueTask: (PlanItem) -> Void
    let reschedule: (PlanItem) -> Void
    let create: (Date, Bool, PlannerBoardSession.Creation) -> Void
    let continueAfter: (PlanItem, PlannerBoardSession.Creation) -> Void
    let openPriority: (PlanItem, PlanQuadrantPage?) -> Void
    let priority: (PlanQuadrantPage, PlanQuadrantProjection.Row) -> PlanQuadrantRowActions
    let advance: (TaskBoardScope.Card, PlanNextStep.Action, UUID) -> Void
    let reportAfterLeaving: (String) -> Void
}

extension PlanCenter {
    func refreshBoardDates() {
        boardSession.refreshDates(now: .now, zone: .current)
        calendarRevision = UUID()
    }

    var linkedTaskBoard: some View {
        let actions = PlannerBoardActions(session: boardSession, request: request,
            pending: sync.requiresRefresh,
            toggle: { item in
                guard viewingTaskBoard, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked board toggle during inline draft") }
                    return
                }
                toggle(item)
            },
            continueTask: { item in
                guard viewingTaskBoard, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked board continueTask during inline draft") }
                    return
                }
                openTaskProgress(item)
            },
            reschedule: { item in
                guard viewingTaskBoard, !entering, !inspector.protectsInput, store.items.contains(item) else {
                    if entering { PlanWorkflow.log.debug("Blocked board reschedule during inline draft") }
                    return
                }
                if item.scheduleParts != nil || item.schedulePinned == true {
                    edit(item)
                } else { quickRescheduleTarget = item }
            },
            create: { day, detailed, placement in
                guard viewingTaskBoard, !inspector.protectsInput, inlineDraftContext.permits(.create), dialog == nil else {
                    if entering { PlanWorkflow.log.debug("Blocked board create during inline draft") }
                    return
                }
                let request = PlanCreationRequest(version: store.generation, day: day, filter: filter)
                if detailed {
                    create(request, detailed: true, placement: placement)
                } else if !beginInlineCreation(request, placement: placement) {
                    PlanWorkflow.log.debug("Board inline creation was rejected")
                }
            },
            continueAfter: { item, placement in
                guard viewingTaskBoard, !entering else {
                    if entering { PlanWorkflow.log.debug("Blocked board continueAfter during inline draft") }
                    return
                }
                continueBoardCreation(item, placement: placement)
            },
            openPriority: locatePriority, priority: boardPriority, advance: advance,
            reportAfterLeaving: { message in
                if !viewingTaskBoard { problem = message }
            })
        return VStack(spacing: MistLayout.gap) {
            if let inline = inlineAccess {
                InlineTaskRow(inline, compact: true).id(inline.entry.id)
                    .padding(.horizontal, PlannerLayout.margin)
            }
            TaskBoardView(model: model, store: store, filter: filter,
                          clearSelection: { filter.selected.removeAll() },
                          edit: { item in
                              guard viewingTaskBoard, !entering else {
                                  if entering { PlanWorkflow.log.debug("Blocked board edit during inline draft") }
                                  return
                              }
                              edit(item)
                          },
                          canMutate: { viewingTaskBoard && inlineDraftContext.permits(.mutate) },
                          reader: completionReader,
                          sheetChanged: { boardSheetPresented = $0 }, inspector: inspector,
                          period: boardSession.board.periodAtEntry(now: .now, zone: .current,
                              locating: boardSession.previousBoard != nil),
                          query: boardSession.board.query, links: actions, displayRevision: boardDisplayRevision)
                .disabled(importing || writes.busy)
        }
    }

    private func boardPriority(_ page: PlanQuadrantPage, _ row: PlanQuadrantProjection.Row) -> PlanQuadrantRowActions {
        let item = row.item
        let source = page.grades[item.id]
        let payload = PlanDragPayload(sessionID: dragSession, storeGeneration: page.input.request.version,
                                      taskID: item.id, fromBacklog: source == nil)
        return PlanQuadrantRowActions(item: item, row: row, source: source, conflict: row.conflict, page: page,
            unavailable: quadrantRestriction(item, page),
            move: { _ = changePriority(page, payload, $0, from: .taskBoard) },
            entering: entering)
    }

    private func locatePriority(_ item: PlanItem, _ page: PlanQuadrantPage?) {
        guard !entering else {
            PlanWorkflow.log.debug("Blocked opening priority from board during inline draft")
            return
        }
        guard viewingTaskBoard, !importing, !writes.busy, !inspector.protectsInput,
              dialog == nil, store.items.contains(item) else { return }
        if let page {
            guard page.input.request == request, page.rows[item.id] == item else {
                problem = PlannerCardUI.unavailable
                return
            }
            guard let saved = store.preferences.quadrantConfig, saved.tagIDs == page.config.tagIDs,
                  saved.parentTagID == page.config.parentTagID else {
                problem = PlannerCardUI.priorityMissing
                return
            }
            let display = boardSession.quadrants.display
            let active = display?.tagIDs == saved.tagIDs && display?.parentTagID == saved.parentTagID
                ? display ?? saved : saved
            boardSession.locateInQuadrants(item, grade: page.grades[item.id], config: active)
        } else if store.preferences.quadrantConfig != nil {
            problem = PlannerCardUI.priorityMissing
            return
        }
        clearFeedback()
        section = .quadrants
        PlanWorkflow.log.debug("Opened priority from board")
    }

    func locateBoard(_ page: PlanQuadrantPage, card: TaskBoardScope.Card, index: PlannerLaneIndex) {
        guard viewingQuadrants, !entering, !importing, !writes.busy, !inspector.protectsInput,
              dialog == nil, request == page.input.request, page.rows[card.item.id] == card.item,
              index.scope.version == store.generation, index.scope.filter == filter,
              index.scope.enabled == model.omniEnabled, index.card(for: card.item) != nil else { return }
        do {
            try store.checkRevision(index.scope.version)
            try TaskBoardArchive(home: store.reportHome).check(index.snapshot)
            try boardSession.locateOnBoard(card, now: .now)
            clearFeedback()
            section = .taskBoard
            PlanWorkflow.log.debug("Opened board from priority")
        } catch { problem = PlannerCardUI.unavailable }
    }

    func advance(_ card: TaskBoardScope.Card, _ action: PlanNextStep.Action, _ version: UUID) {
        guard viewingTaskBoard || viewingQuadrants else { return }
        openNextReservation(card, action, version)
    }

    func openNextReservation(_ card: TaskBoardScope.Card, _ action: PlanNextStep.Action, _ version: UUID,
                             afterSaving: Bool = false) {
        let now = Date(), item = card.item
        let catalog = model.omniEnabled ? store.catalog : nil
        guard !entering else {
            PlanWorkflow.log.debug("Blocked reservation preview during inline draft")
            return
        }
        guard !inspector.protectsInput, inspector.pending == nil,
              !importing, !writes.busy, !calendarSync.busy, !model.inProgress, store.issue == nil,
              dialog == nil, smartSlot == nil, pendingTimeCheck == nil, version == store.generation,
              store.items.contains(item), item.origin != .omniFocus || (model.omniEnabled && !sync.requiresRefresh),
              GanttMove.Access(catalog: catalog, items: store.items).canSchedule(item),
              let step = card.nextStep(now: now, catalog: catalog, settings: store.preferences.effectiveCapacity),
              card.allowsNextStep, step.action == action, !step.active else {
            problem = PlannerCardUI.checkOriginal
            return
        }
        do {
            try store.checkRevision(version)
            clearFeedback()
            switch action {
            case .append:
                let current = try PlanRemainder(item: item, now: now)
                guard WeekBacklogModel.canAppend(item, remainder: current),
                      let gap = current.gapMinutes, gap > .zero else { throw PlanArchivePolicy.stale }
                // The preview subtracts future parts once from the total remaining
                // work. Never pass the already discounted gap as a second estimate.
                let source: SmartBatchInput.Source = afterSaving ? .afterProgress : .remainder
                dialog = .smartBatch(.init(source: source, day: now, version: version,
                                           omniEnabled: model.omniEnabled, items: [item], now: now,
                                           settings: store.preferences.effectiveCapacity))
            case .schedule:
                guard item.scheduleParts == nil, step.nextStart == nil else { throw PlanArchivePolicy.stale }
                if item.actualSeconds > .zero {
                    guard item.origin != .omniFocus else { problem = PlannerCardUI.checkOriginal; return }
                    dialog = .smartBatch(.init(source: .nextSession, day: now, version: version,
                                               omniEnabled: model.omniEnabled, items: [item], now: now,
                                               settings: store.preferences.effectiveCapacity))
                } else {
                    smartSlot = SmartSlotRequest(item: item, day: now, version: version)
                }
            }
            PlanWorkflow.log.debug("Opened task reservation preview, segmented=\(item.scheduleParts != nil)")
        } catch { problem = error.localizedDescription }
    }
}

extension TaskBoardScope.Card {
    var allowsNextStep: Bool {
        !finished && !isHistorical && !closedProject && item.schedulePinned != true &&
            action == .ready && !(item.origin == .omniFocus && item.actualSeconds > .zero)
    }

    func nextStep(now: Date, catalog: OmniCatalog?, settings: PlanCapacitySettings) -> PlanNextStep? {
        guard !isHistorical && !closedProject && !finished else { return nil }
        return PlanNextStep(item: item, now: now, catalog: catalog, settings: settings, schedule: schedule)
    }
}
