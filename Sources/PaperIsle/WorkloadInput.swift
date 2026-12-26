import Foundation
import IsleCore
import OSLog

/// Capture tasks, preferences and the directory in one main-actor read. Never
/// reinterpret a saved group selection against a later set of preferences.
struct WorkloadInput: Identifiable, Sendable {
    let id = UUID()
    let version: UUID
    let watchesLinks: Bool
    let initialCapacity: PlanCapacitySettings
    private let items: [PlanItem]
    private let catalog: OmniCatalog?
    private let preferences: PlanPreferences
    private let filter: PlanFilter
    private let dependencies: [PlanDependency]

    @MainActor init(store: PlanStore, filter: PlanFilter, omniEnabled: Bool) throws {
        let version = store.generation
        guard store.items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard filter.customer == nil || (omniEnabled && store.catalog != nil) else {
            throw OmniFolderIndex.unavailable
        }
        let selected = try filter.validatedSelection(preferences: store.preferences)
        watchesLinks = store.preferences.group == .library && !selected.isEmpty &&
            (filter.source == nil || filter.source == .omniFocus) &&
            store.items.contains { $0.origin == .omniFocus && !$0.missing && ($0.status == .doing || $0.status == .todo) }
        if watchesLinks { try store.taskLinks.checkRevision() }
        try store.checkRevision(version)
        self.version = version
        self.initialCapacity = store.preferences.effectiveCapacity
        self.items = store.items
        self.catalog = omniEnabled ? store.catalog : nil
        self.preferences = store.preferences
        self.filter = filter
        self.dependencies = store.dependencies
        PlanArchivePolicy.log.debug("Workload opened, customer=\(filter.customer != nil), selected=\(filter.selected.count)")
    }

    func scope() throws -> WorkloadScope {
        try WorkloadScope(items: items, catalog: catalog, preferences: preferences, filter: filter,
                          dependencies: dependencies, inputID: id)
    }

    @MainActor func open(_ row: WorkloadAnalysis.Row, from page: WorkloadAnalysis,
                         in store: PlanStore, now: Date = .now) throws -> PlanItem {
        try PlanPolicy.validateDate(now)
        guard page.inputID == id, page.zone == .current, page.measured <= now, now < page.nextRefresh,
              let item = store.items.first(where: { $0.id == row.id }),
              !item.missing, item.status == .todo || item.status == .doing, item == row.task.item,
              page.rows.contains(where: { $0.id == item.id && $0.task.item == item })
        else { throw PlanArchivePolicy.stale }
        try store.checkRevision(version)
        if watchesLinks { try store.taskLinks.checkRevision() }
        return item
    }
}

struct WorkloadSelection: Hashable, Sendable {
    enum Category: Hashable, Sendable {
        case all, flagged, risk(WorkloadAnalysis.Risk)
    }
    var category = Category.flagged
    var day: Date?
    var basis = WorkloadAnalysis.Basis.planned
    var query = ""

    mutating func toggle(_ date: Date) {
        if day == date {
            day = nil
        } else {
            self = Self(category: .all, day: date, basis: day == nil ? .planned : basis)
        }
    }

    mutating func reconcile(_ analysis: WorkloadAnalysis) {
        if let day, !analysis.days.contains(where: { $0.date == day }) { self.day = nil }
    }

    func results(in page: WorkloadAnalysis) throws -> [WorkloadAnalysis.Row] {
        switch category {
        case .all: try page.results(day: day, basis: basis, query: query)
        case .flagged: try page.results(onlyRisk: true, day: day, basis: basis, query: query)
        case .risk(let reason): try page.results(risk: reason, day: day, basis: basis, query: query)
        }
    }
}
