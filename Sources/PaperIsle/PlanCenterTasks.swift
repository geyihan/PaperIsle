import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    var insertionAction: PlanInsertionAction {
        PlanInsertionAction(external: model.omniEnabled && store.catalog?.supportsWriting == true &&
                            !sync.requiresRefresh) { insert($0, kind: $1) }
    }

    func insert(_ anchor: PlanItem, kind: PlanInsertion) {
        let source = viewingQuadrants ? store.preferences.quadrantConfig?.classify(anchor.tags).quadrant : nil
        insert(anchor, kind: kind, quadrant: source)
    }

    func insert(_ anchor: PlanItem, kind: PlanInsertion, quadrant: PlanQuadrant?) {
        guard !associationFailed, inlineDraftContext.permits(.create) else { return }
        guard canEditToday(anchor) else { problem = OmniTodayUI.readOnly; return }
        guard !importing, !writes.busy, store.issue == nil, store.items.contains(anchor),
              insertionAction.allows(anchor) else { problem = PlanArchivePolicy.stale.message; return }
        if viewingQuadrants { quadrantInsertion = quadrant }
        if supportsInline && dialog == nil {
            beginInlineCreation(.init(version: store.generation, day: anchor.planned,
                                      filter: viewingCalendar || viewingQuadrants || viewingTaskBoard ? filter : PlanFilter(),
                                      insertion: LocalInsertion(anchor: anchor, kind: kind)))
        } else if anchor.origin == .omniFocus {
            compose(kind == .child ? .child(anchor) : .sibling(anchor))
        } else {
            create(.init(version: store.generation, day: anchor.planned,
                         filter: viewingCalendar ? filter : PlanFilter(),
                         insertion: LocalInsertion(anchor: anchor, kind: kind)))
        }
    }

    func create(_ request: PlanCreationRequest, detailed: Bool = false,
                placement: PlannerBoardSession.Creation? = nil) {
        guard inlineDraftContext.permits(.create) else { return }
        if viewingTaskBoard {
            boardSession.creation = placement
            boardSession.continuing = false
        }
        if supportsInline && !detailed && request.seed == nil && dialog == nil {
            beginInlineCreation(request, placement: placement)
            return
        }
        clearFeedback()
        guard !importing, !writes.busy else { problem = OmniWritePolicy.busy.message; return }
        createdID = nil
        dialog = .creation(request)
    }

    /// The only entry point that starts an inline creation session. Surface
    /// views provide a request and optional board placement, while all guards,
    /// preparation and continuation rules stay in PlanCenter.
    @discardableResult
    func beginInlineCreation(_ request: PlanCreationRequest,
                             placement: PlannerBoardSession.Creation? = nil,
                             continuing: Bool = false) -> Bool {
        guard inlineDraftContext.permits(.create), supportsInline, dialog == nil,
              !importing, !writes.busy, store.issue == nil, !model.inProgress,
              request.version == store.generation else {
            if !importing && !writes.busy { problem = OmniWritePolicy.busy.message }
            return false
        }
        if viewingTaskBoard {
            if let placement { boardSession.creation = placement }
            if !continuing { boardSession.continuing = false }
        }
        startInline(request, continuing: continuing)
        return true
    }

    private func startInline(_ request: PlanCreationRequest, continuing: Bool = false) {
        guard !entering, dialog == nil, !importing, !writes.busy, store.issue == nil,
              !model.inProgress, request.version == store.generation else {
            problem = OmniWritePolicy.busy.message
            return
        }
        if !continuing { clearFeedback(); createdID = nil; createdToday = nil }
        inlinePreparation = request.id
        let items = store.items, catalog = store.catalog, preferences = store.preferences
        let pending = sync.requiresRefresh, enabled = model.omniEnabled
        let initialSection = section
        Task { @MainActor in
            let job = Task.detached(priority: .userInitiated) {
                try InlineTaskDraft.prepare(request, items: items, preferences: preferences, catalog: catalog,
                                            enabled: enabled, pending: pending)
            }
            defer { if inlinePreparation == request.id { inlinePreparation = nil } }
            do {
                let prepared = try await job.value
                guard inlinePreparation == request.id else { return }
                guard request.version == store.generation, store.issue == nil, section == initialSection,
                      dialog == nil, !importing, !writes.busy, enabled == model.omniEnabled,
                      !prepared.useOmni || !sync.requiresRefresh else { throw PlanArchivePolicy.stale }
                inlineEntry = InlineTaskEntry(prepared)
                PlanWorkflow.log.debug("Opened inline task, external=\(prepared.useOmni), depth=\(prepared.depth)")
            } catch {
                guard inlinePreparation == request.id else { return }
                problem = (continuing ? InlinePlanUI.noNext : "") + error.localizedDescription
                PlanWorkflow.log.warning("Could not prepare inline task, continued=\(continuing)")
            }
        }
    }

    func continueBoardCreation(_ item: PlanItem, placement: PlannerBoardSession.Creation) {
        guard viewingTaskBoard, !entering, dialog == nil, store.items.contains(item) else { return }
        boardSession.creation = placement
        beginInlineCreation(.init(version: store.generation, day: item.planned, filter: filter,
                                  insertion: LocalInsertion(anchor: item, kind: .sibling)), continuing: true)
    }

    func cancelInline(_ entry: InlineTaskEntry) {
        guard inlineEntry === entry, !entry.busy else { return }
        inlineEntry = nil
        PlanWorkflow.log.debug("Cancelled uncommitted inline task")
    }

    func submitInline(_ entry: InlineTaskEntry, _ more: Bool) {
        guard inlineEntry === entry, !entry.busy else { return }
        if entry.draft.title.clean.isEmpty && entry.draft.note.isEmpty { cancelInline(entry); return }
        let typed = entry.draft, enabled = model.omniEnabled, zone = TimeZone.current
        let draft: InlineTaskDraft
        do { draft = try typed.submitting() }
        catch { entry.issue = error.localizedDescription; return }
        entry.busy = true
        entry.issue = nil
        Task { @MainActor in
            guard inlineEntry === entry else { return }
            do {
                guard !importing, !writes.busy, dialog == nil, !model.inProgress,
                      store.issue == nil, draft.version == store.generation else { throw PlanArchivePolicy.stale }
                let transitionBaseline = draft.useOmni ? nil : rendered
                let saved: PlanItem
                if draft.useOmni {
                    let remote = try draft.checkedOmni()
                    switch try await InlineOmniWrite.submit(remote, model: model, writer: completionWriter,
                                                            reader: completionReader) {
                    case .saved(let verified):
                        saved = verified
                    case .needsRefresh(let message):
                        inlineCreationTransition = nil
                        inlineEntry = nil
                        problem = message
                        return
                    }
                } else {
                    saved = try await draft.saveLocalFromUI(store: store, enabled: enabled) {
                        guard inlineEntry === entry, entry.busy, typed.matchesLocalInput(entry.draft),
                              !importing, !writes.busy, dialog == nil, !model.inProgress,
                              model.omniEnabled == enabled, zone == .current else { throw PlanArchivePolicy.stale }
                    }
                    guard inlineEntry === entry else { return }
                    guard typed.matchesLocalInput(entry.draft) else { throw PlanArchivePolicy.savedWithNewInput }
                }
                inlineEntry = nil
                finishCreation(saved, nil)
                if !draft.useOmni,
                   viewingCalendar,
                   store.issue == nil,
                   calendarPage != nil,
                   let transitionBaseline,
                   let currentRendered = rendered,
                   transitionBaseline.version == draft.version,
                   currentRendered.version == draft.version {
                    inlineCreationTransition = PlanInlineCreationTransition.make(
                        from: currentRendered,
                        to: request,
                        createdID: createdID,
                        savedID: saved.id,
                        origin: saved.origin,
                        planned: saved.planned
                    )
                } else {
                    inlineCreationTransition = nil
                }
                // A read-back can reorder rows or move one outside the active filter.
                // Follow the confirmed identity only. Never submit the previous draft again.
                if viewingTaskBoard {
                    boardSession.continuing = more
                } else if more && viewingQuadrants, draft.anchor == nil, let quadrantInsertion {
                    beginInlineCreation(.init(version: store.generation, day: saved.planned, filter: filter,
                                              projectID: saved.project?.id, preferOmni: draft.useOmni,
                                              quadrant: quadrantInsertion), continuing: true)
                } else if more && (createdID == saved.id || createdToday == saved.id) {
                    beginInlineCreation(.init(version: store.generation, day: saved.planned,
                                              filter: viewingCalendar || viewingQuadrants || viewingTaskBoard ? filter : PlanFilter(),
                                              insertion: LocalInsertion(anchor: saved, kind: .sibling)), continuing: true)
                }
            } catch {
                entry.issue = error.localizedDescription
                entry.busy = false
                entry.focus = UUID()
                PlanWorkflow.log.warning("Inline task rejected, external=\(draft.useOmni)")
            }
        }
    }

    func add(_ date: Date?) {
        create(.init(version: store.generation, day: date, filter: filter),
               detailed: viewingCalendar && request.requiresDetailedCreation(on: date))
    }

    func createOmniTask() {
        if viewingToday {
            compose(todayFilter.newTask(at: .now))
        } else {
            create(.init(version: store.generation, day: filter.scope == .unscheduled ? nil : filter.focus,
                         filter: filter, preferOmni: true))
        }
    }

    // The destination may be outside a date or project filter after the
    // refreshed list is projected. Stop only a not-yet-typed continuation.
    func creationOutside() {
        if let entry = inlineEntry, entry.anchor != nil, !entry.busy,
           entry.draft.title.isEmpty, entry.draft.note.isEmpty {
            inlineEntry = nil
        }
        inlinePreparation = nil
        feedback = PlanCreationUI.outside
    }

    func creationVisibility(_ id: UUID, _ visible: Bool) {
        guard createdID == id else { return }
        if !visible { creationOutside() }
        createdID = nil
    }

    func finishCreation(_ item: PlanItem?, _ issue: String?) {
        dialog = nil
        problem = issue
        guard let item else { return }
        associationFailed = issue != nil
        let remote = item.origin == .omniFocus
        feedback = remote ? PlanCreationUI.synced : PlanCreationUI.saved
        PlanWorkflow.log.info("Created task, external=\(remote), linked=\(item.key != nil)")
        if viewingToday && activeCustomer == nil {
            if let source = filter.source, source != item.origin {
                feedback = source == .markdown && item.origin == .local ? OmniTodayUI.createdLocal : PlanCreationUI.outside
                return
            }
            createdToday = item.id
        } else if viewingProjects || viewingToday {
            let sources = viewingToday ? todayFilter.sources : projectSources
            guard sources.includes(item.origin) else { feedback = PlanCreationUI.localOnly; return }
            if viewingToday { createdToday = item.id }
            else { createdID = item.id }
        } else if viewingTaskBoard {
            boardSession.created = PlannerCardTarget(item)
        } else if viewingGantt || viewingQuadrants {
            if viewingQuadrants { boardSession.quadrants.target = PlannerCardTarget(item) }
            createdID = item.id
        } else {
            do {
                if try filter.revealCreated(item, catalog: model.omniEnabled ? store.catalog : nil,
                                            items: store.items, preferences: store.preferences) {
                    weekBreakdown = nil
                    createdID = item.id
                } else {
                    feedback = !remote && filter.customer?.sources == .omni ? PlanCreationUI.localOnly : PlanCreationUI.outside
                }
            } catch {
                PlanWorkflow.log.error("Saved task could not be located in the calendar")
                feedback = PlanCreationUI.unlocated
            }
        }
    }

    func compose(_ target: OmniEditTarget) {
        compose(target, detailed: false)
    }

    func compose(_ target: OmniEditTarget, detailed: Bool) {
        guard canMutatePlanner else { return }
        if case .edit(let item) = target, !canEditToday(item) {
            problem = OmniTodayUI.readOnly
            return
        }
        switch target {
        case .create(let project):
            create(.init(version: store.generation, day: nil, projectID: project, preferOmni: true), detailed: detailed)
            return
        case let .scheduled(project, tag, date, folder, required, ids):
            guard ids?.isEmpty != true, !required || folder != nil || ids != nil || project != nil else {
                problem = OmniWritePolicy.missingProject.message
                return
            }
            let sources = viewingProjects ? projectSources : activeCustomer?.sources ?? .omni
            let scope = folder.map { OmniCustomerScope(folderID: $0, projectID: project, tagID: tag, sources: sources) }
            create(.init(version: store.generation, day: date, filter: PlanFilter(customer: scope),
                         ganttProjects: ids ?? [], projectID: project, tagID: tag, preferOmni: true), detailed: detailed)
            return
        case let .today(project, tag, date):
            create(.init(version: store.generation, day: date, filter: PlanFilter(customer: activeCustomer),
                         projectID: project, tagID: tag, preferOmni: true), detailed: detailed)
            return
        case .child(let anchor) where supportsInline && dialog == nil && !detailed:
            insert(anchor, kind: .child)
            return
        case .sibling(let anchor) where supportsInline && dialog == nil && !detailed:
            insert(anchor, kind: .sibling)
            return
        case .child, .sibling, .edit: break
        }
        perform {
            guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
            guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            guard !importing, !model.omniWrites.busy else { throw OmniWritePolicy.busy }
            let work = try store.preferences.workScope.resolve(catalog: store.catalog)
            let draft = try OmniEditDraft(target: target, catalog: store.catalog, items: store.items,
                                          version: store.generation, work: work)
            dialog = .omni(draft)
        }
    }

    // The directory can change after the row was rendered. Check it again
    // before opening the local editor or requesting an external completion.
    private func canEditToday(_ item: PlanItem) -> Bool {
        guard viewingToday, item.origin == .omniFocus else { return true }
        guard model.omniEnabled, let catalog = store.catalog, let key = item.remoteID,
              !item.missing, catalog.taskIDs.contains(key), store.items.contains(item) else { return false }
        let restrictions = WeekBaseline.Groups(items: store.items, catalog: catalog)
        return restrictions.includes(item) && restrictions.canInspect(item)
    }

    func edit(_ item: PlanItem) {
        guard canMutatePlanner, !importing, !writes.busy, dialog == nil, pendingTimeCheck == nil else { return }
        guard canEditToday(item) else { problem = OmniTodayUI.readOnly; return }
        clearFeedback()
        inspector.open(item, model: model)
    }

    func toggle(_ item: PlanItem) {
        guard canMutatePlanner else { return }
        guard canEditToday(item) else { problem = OmniTodayUI.readOnly; return }
        let mark = PlanCalendarMark(item: item, today: .now,
                                    completion: item.origin == .omniFocus ? completion : .disabled)
        guard let target = mark.toggleTarget else {
            PlanArchivePolicy.log.debug("Calendar completion rejected for read-only task")
            return
        }
        if item.origin == .omniFocus {
            Task { @MainActor in await toggleExternal(item) }
            return
        }
        updateLocalStatus(item, to: target)
    }

    /// One request per clicked row. The store rechecks that exact occurrence
    /// when the request reaches the front, allowing rapid edits on other rows.
    func updateLocalStatus(_ item: PlanItem, to target: PlanStatus) {
        guard item.origin != .omniFocus else { return }
        let clicked = Date.now
        clearFeedback()
        Task { @MainActor in
            do {
                let next = try PlanWorkflow.updating(item, status: target, now: clicked)
                try await store.saveFromUI(next, replacing: item) {
                    guard canMutatePlanner, !model.inProgress, !importing, !writes.busy else {
                        throw PlanArchivePolicy.stale
                    }
                }
                PlanArchivePolicy.log.debug("Changed local task progress")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func toggleExternal(_ item: PlanItem) async {
        guard canMutatePlanner, !importing, !writes.busy, !completing, !model.inProgress, dialog == nil,
              !confirmClear, !confirmSync, model.omniEnabled, store.issue == nil else { return }
        clearFeedback()
        defer { model.updateOmniRefresh() }
        do {
            let outcome = try await writes.toggleCompletion(item, store: store, preferences: { model.extensions },
                                                            sync: sync, writer: completionWriter, reader: completionReader) {
                model.taskLinks.reload()
                if let issue = model.taskLinks.issue { throw Problem(issue) }
                return model.taskLinks.items
            }
            switch outcome {
            case .saved(let saved):
                if saved.remoteID != item.remoteID {
                    feedback = OmniWritePolicy.completedOnce
                } else {
                    feedback = saved.status == .done ? OmniCompletionAccess.finished : OmniCompletionAccess.reopened
                }
            case .needsRefresh(let message):
                problem = message
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    func reveal(_ item: PlanItem) {
        if !item.documentKeys.isEmpty { perform { try model.revealPlan(item) }; return }
        openInOmni(item)
    }

    func locate(_ id: UUID) {
        guard model.omniEnabled, store.items.contains(where: { $0.id == id && !$0.missing && $0.origin == .omniFocus })
        else { problem = OmniWritePolicy.unavailable.message; return }
        clearFeedback()
        projectEntry = nil
        projectSources = .omni
        section = .projects
        revealTask = id
    }

    func openInOmni(_ item: PlanItem) {
        Task {
            do {
                guard store.items.contains(item) else { throw PlanArchivePolicy.stale }
                try store.checkRevision(store.generation)
                try await model.openOmni(item)
            }
            catch { problem = error.localizedDescription }
        }
    }
}
