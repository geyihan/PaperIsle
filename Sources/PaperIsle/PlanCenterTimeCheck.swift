import SwiftUI
import IsleCore
import OSLog

struct PlannerTimeCheck: Identifiable, Sendable {
    static let findSlot = "查找可用时间"
    static let checking = "正在核对时间冲突"
    let proposal: DayTimelineTimeProposal
    let request: PlanRequest
    var id: UUID { proposal.id }

    // Requery just the proposed interval. A drag can cross midnight, and a suggested
    // slot may be outside the visible week. CalendarBusyFeed excludes mirrored events.
    func notice(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                dependencies: [PlanDependency],
                query: (DateInterval) -> CalendarBusyFeed.Result = CalendarBusyFeed.query) throws -> String? {
        guard request.version == proposal.version, request.zone == .current else { throw PlanArchivePolicy.stale }
        var notices = [String]()
        let directory = request.omniEnabled ? catalog : nil
        if let conflict = try PlannerTimeConflicts.notice(for: proposal, items: items, preferences: preferences,
                                                        catalog: directory, dependencies: dependencies,
                                                        omniEnabled: request.omniEnabled) {
            notices.append(conflict)
        }
        try Task.checkCancellation()
        if request.calendarEnabled, let interval = try PlannerTimeConflicts.interval(
            for: proposal, catalog: directory, settings: preferences.effectiveCapacity
        ), let warning = MeetingSchedule.notice(for: interval, feed: query(interval)) {
            notices.append(warning)
        }
        return notices.isEmpty ? nil : notices.joined(separator: PlanReport.Format.paragraph)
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
        guard proposal.version == store.generation else { problem = PlanArchivePolicy.stale.message; return }
        guard proposal.targetClock != nil else { applyTimeProposal(proposal); return }
        clearFeedback()
        pendingTimeCheck = PlannerTimeCheck(proposal: proposal, request: request)
    }

    func checkTimeProposal(_ check: PlannerTimeCheck) async {
        guard pendingTimeCheck?.id == check.id else { return }
        defer { if pendingTimeCheck?.id == check.id { pendingTimeCheck = nil } }
        let items = store.items, preferences = store.preferences, dependencies = store.dependencies
        let catalog = model.omniEnabled ? store.catalog : nil
        let worker = Task.detached(priority: .userInitiated) {
            try check.notice(items: items, preferences: preferences, catalog: catalog, dependencies: dependencies)
        }
        do {
            let notice = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            guard !Task.isCancelled, pendingTimeCheck?.id == check.id else { return }
            guard request == check.request, !entering, !inspector.dirty, dialog == nil,
                  !importing, !writes.busy, store.issue == nil else { throw PlanArchivePolicy.stale }
            if let notice {
                meetingConfirmation = .init(proposal: check.proposal, notice: notice, request: check.request)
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
