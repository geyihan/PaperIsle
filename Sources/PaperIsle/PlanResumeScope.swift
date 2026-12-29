import Foundation
import IsleCore

extension PlanResume {
    /// The calendar selection and today's personal/customer list have
    /// different filters. Match today before taking each project's newest
    /// activity so a hidden task cannot displace a visible one.
    static func matchingToday(_ today: OmniTodayIndex.Filter, items: [PlanItem],
                              preferences: PlanPreferences, filter: PlanFilter,
                              catalog: OmniCatalog?, enabled: Bool) throws -> Set<UUID> {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard today.folderID == filter.customer?.folderID else { throw OmniFolderIndex.unavailable }
        if let customer = filter.customer {
            guard enabled, let catalog, customer.sources == today.sources,
                  customer.projectID == today.projectID, customer.tagID == today.tagID
            else { throw OmniFolderIndex.unavailable }
            let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: preferences.workScope)
            return try index.resumableIDs(filter: today)
        }
        let index = try OmniTodayIndex.Personal(items: items, catalog: catalog, enabled: enabled,
                                                preferences: preferences, origin: filter.source)
        return try index.resumableIDs(filter: today)
    }

    /// Focus children stay in the root project and respect the customer
    /// scope, including its exact tag. They do not apply calendar tag,
    /// library or availability filters. Keep those selections in the editor.
    static func focusFilter(_ filter: PlanFilter, today: OmniTodayIndex.Filter?,
                            preferences: PlanPreferences) -> PlanFilter? {
        guard !filter.hideUnavailable, filter.selected.isEmpty || preferences.group == .project else { return nil }
        guard let today else { return filter }
        guard today.query.clean.isEmpty, filter.selected.isEmpty else { return nil }
        let base = OmniTodayIndex.Filter(customer: filter.customer)
        guard today.folderID == base.folderID, today.sources == base.sources, today.tag == base.tag else { return nil }
        var result = filter
        if today.project != base.project {
            guard base.project == .all, preferences.group == .project else { return nil }
            result.selected = [today.projectID ?? PlanProjection.unassigned]
        }
        return result
    }
}
