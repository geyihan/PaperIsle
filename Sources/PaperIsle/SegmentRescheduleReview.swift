import Foundation
import IsleCore
import OSLog

/// Freeze all sources on the main actor, and query the calendar, dependency
/// archive and occupied intervals off it. A preview never writes to the store.
struct SegmentRescheduleReview: Sendable {
    struct Choice: Identifiable, Sendable {
        let part: PlanSchedulePart
        let lags: GanttLagArchive.Snapshot
        let configuration: CalendarBusyFeed.Settings
        let omniEnabled: Bool
        let id: Date
    }

    struct Preview: Sendable {
        let conflicts: PlanPartsEditorConflicts
        var choices = [Choice]()
        var issue: String?
    }

    let input: PlanPartsEditorDraft
    let omniEnabled: Bool
    let configuration = CalendarBusyFeed.settings()
    let mirrors = CalendarMirrorIndex.current.revision
    private let items: [PlanItem]
    private let catalog: OmniCatalog?
    private let preferences: PlanPreferences
    private let dependencies: [PlanDependency]
    private let archive: GanttLagArchive
    private let check: @Sendable () throws -> Void

    @MainActor init(store: PlanStore, draft: PlanPartsEditorDraft, omniEnabled: Bool) {
        self.input = draft
        self.omniEnabled = omniEnabled
        items = store.items
        catalog = omniEnabled ? store.catalog : nil
        preferences = store.preferences
        dependencies = store.dependencies
        archive = GanttLagArchive(home: store.reportHome)
        check = store.reviewRevisionCheck()
    }

    var current: Bool {
        configuration == CalendarBusyFeed.settings() && mirrors == CalendarMirrorIndex.current.revision
    }

    private func plan(_ parts: [PlanSchedulePart]) throws -> SegmentReschedulePlan {
        try check()
        return try SegmentReschedulePlan(original: input.original, parts: parts, version: input.version,
            now: .now, items: items, catalog: catalog, preferences: preferences,
            dependencies: dependencies, archive: archive)
    }

    func conflicts(_ parts: [PlanSchedulePart], only id: UUID? = nil) throws -> PlanPartsEditorConflicts {
        try PlanPartsEditorConflicts.check(original: input.original, parts: parts, version: input.version,
            items: items, preferences: preferences, catalog: catalog, dependencies: dependencies,
            omniEnabled: omniEnabled, calendarEnabled: configuration.enabled, only: id)
    }

    func preview(target: UUID?, includeWeekends: Bool) throws -> Preview {
        let parts = try input.previewParts()
        var preview = Preview(conflicts: try conflicts(parts, only: target))
        guard let target else { return preview }
        do {
            let plan = try plan(parts)
            let anchor = input.suggestionAnchor.flatMap { $0.id == target && parts.contains($0) ? $0 : nil }
            let options = try plan.suggestions(for: target, includeWeekends: includeWeekends,
                                               calendarEnabled: configuration.enabled, anchor: anchor)
            try archive.check(plan.lags)
            try check()
            preview.choices = try options.map {
                Choice(part: $0, lags: plan.lags, configuration: configuration, omniEnabled: omniEnabled,
                       id: try $0.interval().start)
            }
            PlanArchivePolicy.log.debug("Segment alternatives ready, count=\(options.count)")
        } catch {
            try Task.checkCancellation()
            preview.issue = (error as? Problem)?.message ?? SegmentReschedulePlan.stale.message
            PlanArchivePolicy.log.notice("Segment alternative unavailable")
        }
        return preview
    }

    func recheck(_ choices: [UUID: Choice], parts: [PlanSchedulePart]) throws -> GanttLagArchive.Snapshot? {
        guard !choices.isEmpty else { return nil }
        let fresh = try plan(parts)
        guard choices.values.allSatisfy({
            $0.lags == fresh.lags && $0.configuration == configuration && $0.omniEnabled == omniEnabled
        }) else { throw SegmentReschedulePlan.stale }
        try fresh.recheck(choices.mapValues(\.part), calendarEnabled: configuration.enabled)
        try archive.check(fresh.lags)
        try check()
        return fresh.lags
    }
}
