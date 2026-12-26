import AppKit
import SwiftUI
import IsleCore
import OSLog

extension PlanCenter {
    func setCustomer(_ scope: OmniCustomerScope?) {
        clearFeedback()
        filter.setCustomer(scope)
        todayFilter = .init(customer: scope)
        todayScope = .all
        createdID = nil
        createdToday = nil
        PlanArchivePolicy.log.info("Planner folder filter active=\(scope != nil, privacy: .public)")
    }

    func switchSources(_ sources: CustomerSources) {
        guard let scope = activeCustomer, scope.sources != sources, dialog == nil, !importing else { return }
        perform {
            guard try store.catalog?.contains(scope) == true else { throw OmniFolderIndex.unavailable }
            // Keep each view's query and grouping intact. A change of origin
            // cannot clear a restrictive project or tag to reveal more rows.
            if filter.customer?.folderID == scope.folderID {
                filter.customer?.sources = sources
                filter.source = sources.planOrigin
            }
            if todayFilter.folderID == scope.folderID { todayFilter.sources = sources }
            createdID = nil
            createdToday = nil
            PlanArchivePolicy.log.info("Customer sources changed, mixed=\(sources == .all, privacy: .public)")
        }
    }

    func showProjects(_ folderID: String?) {
        clearFeedback()
        revealTask = nil
        projectSources = folderID == nil ? .omni : activeCustomer?.sources ?? .omni
        projectEntry = folderID
        section = .projects
    }

    func openFolder(_ folderID: String, _ destination: OmniFolderDestination, _ sources: CustomerSources) {
        let scope = OmniCustomerScope(folderID: folderID, sources: sources)
        perform {
            guard model.omniEnabled, !importing, try store.catalog?.contains(scope) == true
            else { throw OmniFolderIndex.unavailable }
            switch destination {
            case .calendar:
                setCustomer(scope)
                section = .calendar
            case .gantt:
                setCustomer(scope)
                section = .gantt
            case .today:
                setCustomer(scope)
                section = .today
            case .report:
                showWorkDay(.init(customer: scope))
            case .workWeek:
                showWorkWeek(.init(customer: scope))
            case .period:
                showPeriod(.init(customer: scope))
            }
        }
    }

    func showWorkDay(_ selection: OmniTodayIndex.Filter) {
        perform {
            guard model.omniEnabled, !importing, !writes.busy, !sync.requiresRefresh else {
                throw WorkDayInput.unavailable
            }
            dialog = .workDay(try WorkDayInput(store: store, filter: selection, shelves: model.shelves))
        }
    }

    func showPeriod(_ selection: OmniTodayIndex.Filter, kind: ReportContext.Kind = .month) {
        perform {
            guard dialog == nil, model.omniEnabled, !importing, !writes.busy, !sync.requiresRefresh,
                  store.issue == nil, let unit = kind.periodUnit else { throw WorkWeekInput.unavailable }
            let input = try WorkWeekInput(store: store, filter: selection)
            let start = try ReportPeriod(unit: unit, focus: input.opened, now: input.opened).start
            let scope = ReportContext(kind: kind, date: start, filter: selection)
            try scope.validate()
            dialog = .period(input, scope, nil)
        }
    }

    func showWorkWeek(_ selection: OmniTodayIndex.Filter) {
        perform {
            guard model.omniEnabled, !importing, !writes.busy, !sync.requiresRefresh,
                  store.issue == nil else { throw WorkWeekInput.unavailable }
            dialog = .workWeek(try WorkWeekInput(store: store, filter: selection, shelves: model.shelves))
        }
    }

    func clearFeedback() { problem = nil; feedback = nil }

    func previewMove(_ item: PlanItem, day: Date, version: UUID, project: String) {
        guard viewingGantt, dialog == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            if item.origin == .omniFocus {
                guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            }
            let change = try GanttMove(item: item, target: day, version: version, store: store)
            createdID = nil
            dialog = .move(change, project: project)
            PlanArchivePolicy.log.info("Gantt move preview opened, external=\(item.origin == .omniFocus)")
        }
    }

    func previewRegroup(_ item: PlanItem, key: String, version: UUID) {
        guard viewingGantt, dialog == nil, pendingRegroup == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            let change = try GanttRegroup(item: item, key: key, version: version, store: store, omniEnabled: model.omniEnabled)
            if item.origin == .omniFocus {
                guard model.omniEnabled, !sync.requiresRefresh else { throw OmniWritePolicy.pending }
                dialog = .omni(try change.remoteDraft(in: store))
            } else {
                pendingRegroup = change
            }
        }
    }

    func previewFourWayMove(_ item: PlanItem, target: GanttFourWayTarget, version: UUID, project: String) {
        guard viewingGantt, dialog == nil, !confirmClear, !confirmSync else { return }
        perform {
            guard !importing, !writes.busy, !model.inProgress else { throw OmniWritePolicy.busy }
            if item.origin == .omniFocus {
                guard model.omniEnabled else { throw ExtensionPreferences.unavailable }
                guard !sync.requiresRefresh else { throw OmniWritePolicy.pending }
            }
            let change = try GanttMove(
                item: item, target: target.targetDay, version: version, store: store,
                kind: target.kind, targetDurationDays: target.newDurationDays
            )
            createdID = nil
            dialog = .move(change, project: project)
            PlanArchivePolicy.log.info("Gantt 4-way move opened, kind=\(String(describing: target.kind), privacy: .public)")
        }
    }

    func perform(_ work: () throws -> Void) {
        clearFeedback()
        do { try work() } catch { problem = error.localizedDescription }
    }

    func shift(_ steps: Int) {
        if let date = filter.shifting(steps) { filter.focus = date }
    }

    func showDay(_ date: Date) { filter.selectDay(date) }
}
