import SwiftUI
import IsleCore
import OSLog

struct PlannerTimeCheck: Identifiable, Sendable {
    static let findSlot = "查找可用时间"
    static let checking = "正在核对时间冲突"
    let proposal: DayTimelineTimeProposal
    let request: PlanRequest
    var accepted: PlanPartsEditorConflicts? = nil
    var id: UUID { proposal.id }

    struct Result: Equatable, Sendable {
        let notice: String?
        var partConflicts: PlanPartsEditorConflicts? = nil
    }

    // Requery just the proposed interval. A drag can cross midnight, and a suggested
    // slot may be outside the visible week. CalendarBusyFeed excludes mirrored events.
    func notice(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                dependencies: [PlanDependency],
                query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> String? {
        try evaluate(items: items, preferences: preferences, catalog: catalog,
                     dependencies: dependencies, query: query).notice
    }

    func evaluate(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                  dependencies: [PlanDependency],
                  query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> Result {
        guard request.version == proposal.version, request.zone == .current else { throw PlanArchivePolicy.stale }
        let directory = request.omniEnabled ? catalog : nil
        if let id = proposal.partID {
            let bounds = try GanttDateBounds.timeBlock(for: proposal.item, items: items, catalog: directory)
            let edit = try GridPartEdit(proposal, bounds: bounds)
            let conflicts = try PlanPartsEditorConflicts.check(original: proposal.item, parts: edit.parts,
                version: proposal.version, items: items, preferences: preferences, catalog: directory,
                dependencies: dependencies, omniEnabled: request.omniEnabled, calendarEnabled: request.calendarEnabled,
                only: id, query: query)
            guard let warning = conflicts.warning, conflicts != accepted else { return Result(notice: nil) }
            let description = [warning, conflicts.detail(for: id)].compactMap { $0 }
                .joined(separator: PlanReport.Format.paragraph)
            return Result(notice: description, partConflicts: conflicts)
        }
        guard proposal.partMinutes == nil else { throw PlanPolicy.invalid }
        guard let interval = try PlannerTimeConflicts.interval(for: proposal, catalog: directory,
            settings: preferences.effectiveCapacity) else { return Result(notice: nil) }
        let conflicts = try PlanPartsEditorConflicts.single(interval, proposal: proposal, items: items,
            preferences: preferences, catalog: directory, dependencies: dependencies, omniEnabled: request.omniEnabled,
            calendarEnabled: request.calendarEnabled, query: query)
        guard conflicts != accepted, let description = conflicts.singleDescription(for: proposal.item.id)
        else { return Result(notice: nil) }
        return Result(notice: description, partConflicts: conflicts)
    }
}

extension PlanCenter {
    @ViewBuilder var timeCheckIndicator: some View {
        if pendingTimeCheck != nil {
            HStack(spacing: MistLayout.gap) {
                ProgressView().controlSize(.small)
                Text(PlannerTimeCheck.checking).font(.callout)
                Button(Layout.cancel) { pendingTimeCheck = nil }
            }
            .padding(MistLayout.gap)
            .background(Ink.sheet, in: Capsule())
        }
    }

    func handleTimeBlockProposal(_ proposal: DayTimelineTimeProposal) {
        guard dialog == nil, !entering, !importing, !writes.busy, !inspector.dirty, store.issue == nil,
              pendingTimeCheck == nil, meetingConfirmation == nil else { return }
        guard proposal.version == store.generation, proposal.shownPartConflicts == nil else {
            problem = PlanArchivePolicy.stale.message
            return
        }
        guard proposal.targetClock != nil else { applyTimeProposal(proposal); return }
        clearFeedback()
        pendingTimeCheck = PlannerTimeCheck(proposal: proposal, request: request)
    }

    func confirmTimeProposal(_ confirmation: MeetingSchedule.Confirmation) {
        guard request == confirmation.request, pendingTimeCheck == nil else {
            problem = PlanArchivePolicy.stale.message
            return
        }
        // A user may have left the confirmation open while a meeting moved.
        // Compare exact clipped intervals, not the displayed rounded minute count.
        var proposal = confirmation.proposal
        let accepted = proposal.shownPartConflicts
        proposal.shownPartConflicts = nil
        pendingTimeCheck = PlannerTimeCheck(proposal: proposal, request: request, accepted: accepted)
    }

    func checkTimeProposal(_ check: PlannerTimeCheck) async {
        guard pendingTimeCheck?.id == check.id else { return }
        defer { if pendingTimeCheck?.id == check.id { pendingTimeCheck = nil } }
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = model.omniEnabled ? store.catalog : nil
        let mirrors = CalendarMirrorIndex.current.revision
        let settings = CalendarBusyFeed.settings()
        let worker = Task.detached(priority: .userInitiated) {
            try check.evaluate(items: items, preferences: preferences, catalog: catalog, dependencies: dependencies)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, pendingTimeCheck?.id == check.id else { return }
            guard request == check.request, !entering, !inspector.dirty, dialog == nil,
                  !importing, !writes.busy, store.issue == nil else { throw PlanArchivePolicy.stale }
            if check.request.calendarEnabled {
                guard mirrors == CalendarMirrorIndex.current.revision, settings == CalendarBusyFeed.settings()
                else { throw PlanArchivePolicy.stale }
            }
            if let notice = result.notice {
                var proposal = check.proposal
                proposal.shownPartConflicts = result.partConflicts
                meetingConfirmation = .init(proposal: proposal, notice: notice, request: check.request)
            } else {
                applyTimeProposal(check.proposal)
            }
        } catch {
            guard !Task.isCancelled, pendingTimeCheck?.id == check.id else { return }
            PlanArchivePolicy.log.notice("Time proposal rejected while checking conflicts")
            problem = error.localizedDescription
        }
    }
}
