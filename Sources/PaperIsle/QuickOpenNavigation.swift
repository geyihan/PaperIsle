import Foundation
import IsleCore
import OSLog
import SwiftUI

/// One-shot handoff to an explicitly requested planner sheet. No navigation
/// request is persisted or interpreted as a task creation request.
struct QuickOpenNavigation {
    enum Destination {
        case project(String)
        case view(PlannerSmartView)
        case timeline, morning, evening
    }

    let version: UUID
    let permit: UUID?
    let destination: Destination

    @MainActor func validate(in model: Workspace) throws {
        try model.plans.checkRevision(version)
        guard !model.inProgress, !model.planner.planWrites.busy, !model.omniWrites.busy,
              model.omniRefresh.reading == nil else { throw OmniWritePolicy.busy }
        if let permit { try model.checkQuickPermit(permit) }
    }
}

extension Workspace {
    fileprivate func checkQuickPermit(_ id: UUID?) throws {
        let active = omniRefresh.permit
        guard omniEnabled, active.identity == id, active.current,
              !omniRefresh.requiresRefresh else { throw ExtensionPreferences.unavailable }
        try active.checkSettings()
    }

    func validateQuickOpen() throws {
        guard case .quickOpen = panel, !inProgress, !plannerHomeLocked, canSwitchEditor,
              writingReader?.writing == nil, !planner.planWrites.busy,
              !omniWrites.busy else { throw Problem(PlannerHomeUI.pending) }
    }

    /// Re-resolve an exact task occurrence, scope and permission at click time.
    /// A local project stays in the palette, scoped by ID rather than its label.
    func openQuickPlan(_ target: QuickOpenPalette.Target, page: QuickOpenPalette) throws -> PlanFacet? {
        try validateQuickOpen()
        guard let source = page.version, page.rows.contains(where: { $0.id == target }),
              omniRefresh.reading == nil else { throw PlanArchivePolicy.stale }
        let version: UUID
        if let digest = page.sourceDigest {
            guard digest == plans.reportDigest else { throw PlanArchivePolicy.stale }
            version = plans.generation
        } else { version = source }
        try plans.checkRevision(version)
        let catalog = omniEnabled && page.permit != nil ? plans.catalog : nil
        let scope = plans.preferences.workScope
        if scope.requiresCatalog { try checkQuickPermit(page.permit) }
        let destination: QuickOpenNavigation.Destination
        var needsOmni = scope.requiresCatalog
        switch target {
        case .entry:
            throw PlanArchivePolicy.stale
        case let .task(id, occurrence):
            guard let item = plans.items.first(where: { $0.id == id && $0.reviewIdentity == occurrence })
            else { throw PlanArchivePolicy.stale }
            if item.origin == .omniFocus { try checkQuickPermit(page.permit) }
            let access = try QuickOpenPlans.Access(work: scope, items: plans.items, catalog: catalog)
            guard access.includes(item) else { throw PlanWorkScope.outside }
            panel = nil
            showPlans(seed: item, inspecting: true)
            return nil
        case let .project(facet, remote):
            let access = try QuickOpenPlans.Access(work: scope, items: plans.items, catalog: catalog)
            guard access.work.allowsProject(facet.id) else { throw PlanWorkScope.outside }
            if !remote {
                guard plans.items.contains(where: {
                    $0.project?.id == facet.id && $0.origin != .omniFocus && access.includes($0)
                }) else { throw PlanArchivePolicy.stale }
                return facet
            }
            try checkQuickPermit(page.permit)
            guard let catalog,
                  catalog.projects.contains(where: { $0.id == facet.id && QuickOpenPlans.projectVisible($0) }),
                  try catalog.projectFacets().contains(facet) else { throw PlanArchivePolicy.stale }
            needsOmni = true
            destination = .project(facet.id)
        case let .view(view):
            guard PlannerSmartViewStore(home: plans.reportHome).load().contains(view) else { throw PlanArchivePolicy.stale }
            _ = try view.application()
            needsOmni = needsOmni || view.source == .omniFocus
            destination = .view(view)
        case let .command(command):
            switch command {
            case .timeline: destination = .timeline
            case .morning: destination = .morning
            case .evening: destination = .evening
            case .calendar, .today, .board, .quadrants, .gantt:
                guard !plannerVisible || showingPlannerHome else { throw PlanArchivePolicy.stale }
                panel = nil
                openPlannerHome(command.section)
                return nil
            }
        }
        if needsOmni { try checkQuickPermit(page.permit) }
        planner.quickRequest = QuickOpenNavigation(version: version, permit: needsOmni ? page.permit : nil,
                                                   destination: destination)
        planner.inspectionID = nil
        panel = .planner(nil)
        return nil
    }
}

extension PlanCenter {
    func applyQuickRequest() {
        guard !embedded, let jump = model.planner.quickRequest else { return }
        model.planner.quickRequest = nil
        do {
            guard seed == nil, case .planner(nil, false) = model.panel else { throw PlanArchivePolicy.stale }
            try jump.validate(in: model)
            switch jump.destination {
            case let .project(id):
                guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                initialProjectID = id
                showProjects(nil)
            case let .view(view):
                guard smartViews.contains(view) else { throw PlanArchivePolicy.stale }
                applySmartView(view)
            case .timeline, .morning, .evening:
                let day = PlanPolicy.calendar.startOfDay(for: .now)
                filter = PlanFilter(scope: .day, focus: day)
                if case .timeline = jump.destination { showDayTimeline(day) }
                else { quickRoutine = jump }
            }
        } catch {
            problem = error.localizedDescription
            PlanWorkflow.log.warning("Discarded changed quick open request")
        }
    }

    // Morning capacity must use the same calendar feed as the normal button.
    func openQuickRoutineIfReady() {
        guard let jump = quickRoutine, rendered == request else { return }
        quickRoutine = nil
        do {
            guard viewingCalendar, filter.scope == .day, dialog == nil, !entering, !inspector.protectsInput,
                  filter.focus == request.today else { throw PlanArchivePolicy.stale }
            try jump.validate(in: model)
            switch jump.destination {
            case .morning: dialog = .dayMorning
            case .evening: dialog = .dayEvening
            default: throw PlanArchivePolicy.stale
            }
        } catch { problem = error.localizedDescription }
    }
}
