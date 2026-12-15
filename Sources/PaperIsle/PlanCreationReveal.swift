import Foundation
import OSLog

extension PlanFilter {
    /// The local editor returns its draft. Resolve the actual saved row because
    /// the store normalizes the day and may set the original date on first save.
    /// Never drop an active filter just to make a new row visible.
    mutating func revealCreated(_ item: PlanItem, catalog: OmniCatalog?, items: [PlanItem],
                                preferences: PlanPreferences) throws -> Bool {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try item.validate()
        let selection = try validatedSelection(preferences: preferences)
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { return false }
        let customer = try customerResolution(in: catalog, work: work)
        var match: PlanItem?
        for saved in items where saved.id == item.id {
            guard match == nil else { throw PlanArchivePolicy.invalidSync }
            match = saved
        }
        guard let saved = match, saved.origin == item.origin, saved.remoteID == item.remoteID else {
            throw PlanArchivePolicy.stale
        }
        try saved.validate()
        guard work.includes(saved), !saved.missing, source == nil || source == saved.origin,
              saved.status.countsAsWork || showCancelled,
              customer?.includes(saved) ?? true else { return false }

        // The customer calendar only derives tag branches from its own rows.
        // Resolve the tree only when a collapsed tag can affect membership.
        var parents = [String: String]()
        if preferences.group == .tag && !selection.isEmpty && !preferences.collapsed.isEmpty {
            parents = try PlanTagTree.scoped(items, catalog: catalog, customer: customer, work: work).parent
        }
        func matchesGroup(_ task: PlanItem) -> Bool {
            PlanProjection.matchesGroup(task, preferences: preferences, selected: selection, tagParents: parents)
        }
        guard matchesGroup(saved) else { return false }
        var day = saved.planned
        if day == nil, let catalog, let id = saved.remoteID, catalog.parents[id] != nil {
            let tree = try OmniTaskTree(catalog: catalog, items: items, includeCancelled: showCancelled)
            if let schedule = tree.schedules[saved] {
                // A follower is visible only through a matching chain to an
                // assigned parent. An excluded ancestor must stay excluded.
                var current = saved
                while current.planned == nil {
                    guard let parent = tree.parent(of: current), customer?.includes(parent) ?? true,
                          matchesGroup(parent) else { return false }
                    current = parent
                }
                day = schedule.day
            }
        }
        try Task.checkCancellation()
        focusSchedule(day, inherited: saved.planned == nil)
        PlanArchivePolicy.log.debug("Calendar creation matched, scheduled=\(day != nil), selected=\(selection.count)")
        return true
    }
}
