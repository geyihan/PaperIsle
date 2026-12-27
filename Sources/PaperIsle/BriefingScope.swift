import Foundation
import IsleCore

/// Resolve the customer and read the unfolded outline from the same snapshot.
/// Keep the full project membership here, including projects with no tasks.
/// The briefing applies tag and project-status filters when assembling evidence.
struct BriefingScope: Sendable {
    let customer: OmniCustomerScope
    let now: Date
    let label: String
    let projectIDs: Set<String>
    let projectNames: [String: String]
    let historicalTaskIDs: Set<UUID>
    /// Project health uses the same visible leaves as the report, before the
    /// tag filter. Past occurrences may contribute only completed work.
    let activityIDs: Set<UUID>
    let waitingTagIDs: Set<String>
    let page: OmniProjectIndex.Page
    private let manualClocks: [String: PlanClock]

    func plannedTime(for item: PlanItem, schedule: OmniPlanSchedule, in zone: TimeZone = .current) -> Date? {
        guard let clock = item.plannedClock ?? item.remoteID.flatMap({ manualClocks[$0] }) else {
            return schedule.time
        }
        // A gap or repeated hour has no single instant. Keep the day only,
        // without resurrecting the overridden time from the synced plan.
        return clock.exactDate(on: schedule.day, in: zone)
    }

    init(customer: OmniCustomerScope, catalog: OmniCatalog, items: [PlanItem],
         preferences: PlanPreferences, now: Date) throws {
        try Task.checkCancellation()
        try customer.validate()
        try PlanPolicy.validateDate(now)
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try preferences.validate()
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let directory = try OmniFolderIndex(catalog: catalog, work: work)
        guard let branch = try directory.resolve(customer) else { throw OmniFolderIndex.unavailable }

        let index = try OmniProjectIndex(catalog: catalog, items: items, sources: customer.sources,
                                         workScope: preferences.workScope)
        let selection = customer.projectID.map(OmniProjectIndex.Key.project) ?? .folder(customer.folderID)
        let page = try index.page(selection: selection, scope: .all, collapsed: [], now: now,
                                  projectFolderID: customer.projectID == nil ? nil : customer.folderID)
        guard page.sources == branch.sources, page.projectIDs.count == branch.projectIDs.count,
              Set(page.projectIDs) == branch.projectIDs else { throw PlanArchivePolicy.invalidSync }
        var historical = Set<UUID>(), activity = Set<UUID>(), clocks = [String: PlanClock]()
        for row in page.rows {
            try Task.checkCancellation()
            if let id = row.item.remoteID {
                // The unfolded page is in parent-first order. Propagate a
                // manual clock only where the schedule itself is inherited.
                if let clock = row.item.plannedClock { clocks[id] = clock }
                else if row.schedule?.inherited == true, let parent = catalog.parents[id] {
                    clocks[id] = clocks[parent]
                }
                if !ExistingTaskLink.isCurrent(id, catalog: catalog) {
                    historical.insert(row.id)
                    if row.item.status != .done { continue }
                }
            }
            if !row.hasChildren && !row.item.missing { activity.insert(row.id) }
        }
        try Task.checkCancellation()
        self.customer = customer
        self.now = now
        label = branch.label
        projectIDs = branch.projectIDs
        projectNames = directory.projectNames.filter { branch.projectIDs.contains($0.key) }
        historicalTaskIDs = historical
        activityIDs = activity
        manualClocks = clocks
        waitingTagIDs = Set(directory.tags.compactMap { tag in
            catalog.tagMeta?[tag.id]?.status == .onHold && catalog.droppedTagIDs?.contains(tag.id) != true
                ? tag.id : nil
        })
        self.page = page
    }
}
