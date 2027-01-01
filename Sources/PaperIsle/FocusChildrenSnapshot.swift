import Foundation
import IsleCore

/// A legacy record may have filtered local and remote tasks by the same tag.
/// Keep the original filter, never a cached set of customer project IDs.
struct FocusChildrenScope: Sendable, Equatable {
    let filter: PlanFilter
    let known: Bool

    func resolve(root: PlanItem, catalog: OmniCatalog?, work: PlanWorkScope.Resolution) throws
        -> OmniFolderIndex.Resolution? {
        guard known else { throw FocusPolicy.unverifiedScope }
        guard filter.source == nil || filter.source == root.origin,
              work.includes(root) else { throw PlanWorkScope.outside }
        let customer = try filter.customerResolution(in: catalog, work: work)
        guard customer?.includes(root) != false else { throw OmniFolderIndex.unavailable }
        if let tag = customer?.tagID { try catalog?.checkTagSelection([tag]) }
        return customer
    }
}

extension FocusChildrenScope {
    @MainActor init(session: FocusSessionState, group: PlanGroup) {
        let filter = session.returnFilter
        self.init(filter: filter, known: session.hasFocusScope && (filter.selected.isEmpty || session.focusGroup == group))
    }
}

/// The hierarchy is for display. The two action sets are narrower and refer
/// only to exact rows in the same source revision, including occurrence IDs.
struct FocusChildrenSnapshot: Sendable {
    let root: PlanItem
    let context: FocusChildrenScope
    let rows: [FocusChildrenHierarchy.Row]
    private let records: [UUID: PlanItem]
    private let parents: Set<UUID>
    private let leaves: Set<UUID>

    static func title(_ raw: String) throws -> String {
        try PlanPolicy.checkInput(raw, FocusChildrenUI.name, limit: PlanPolicy.maxTitle)
        let value = raw.clean
        try PlanPolicy.check(value, FocusChildrenUI.name, limit: PlanPolicy.maxTitle)
        return value
    }

    func contains(_ item: PlanItem) -> Bool { records[item.id] == item }
    func parentTitle(_ id: UUID) -> String? { records[id]?.title }
    func canAdd(_ item: PlanItem) -> Bool { parents.contains(item.id) && contains(item) }
    func canToggle(_ item: PlanItem) -> Bool { leaves.contains(item.id) && contains(item) }

    init(root: PlanItem, items: [PlanItem], catalog: OmniCatalog?, scope: PlanWorkScope = .init(),
         context: FocusChildrenScope, links: [TaskLink] = [], lastSync: Date? = nil,
         linksAvailable: Bool = true) throws {
        let work = try scope.resolve(catalog: catalog)
        let customer = try context.resolve(root: root, catalog: catalog, work: work)
        self.context = context
        let hierarchy = try FocusChildrenHierarchy(root: root, items: items, catalog: catalog)
        self.root = root
        let remote = root.origin == .omniFocus
        let access = remote ? OmniCompletionAccess(enabled: true, catalog: catalog, items: items) : .disabled
        let series = remote ? WeekIdentities.series(in: items) : []
        let capacity = PlanCreationCapacity(items: items, catalog: catalog, links: links,
                                            lastSync: lastSync, available: linksAvailable)

        func writable(_ item: PlanItem, asParent: Bool) -> Bool {
            guard !item.missing, item.origin == root.origin, item.project?.id == root.project?.id,
                  item.status != .cancelled, !asParent || LocalTaskTree.open(item.status) else { return false }
            if item.origin == .local { return !asParent || LocalTaskTree.canAddChild(to: item) }
            // A completed date may have been inherited. Also require every
            // ancestor to be open, and the host to check the explicit date.
            guard remote, let id = item.remoteID, let catalog, access.allows(item),
                  !access.belongsToSeries(id), !series.contains(id), item.reviewID == nil,
                  catalog.completionStates?[id]?.modified != nil,
                  let meta = catalog.taskMeta?[id], meta.availability != .dropped,
                  !asParent || meta.completedByChildren == false else { return false }
            if item.status == .done { return item.completed != nil && meta.availability == .completed }
            return item.status == .todo && meta.availability != .completed
        }

        // Parents above the focused branch can close a child or advance its
        // series too. Calculate the root's absolute level before walking down.
        var eligible = true
        if remote, let projectID = root.project?.id {
            let project = catalog?.projects.first { $0.id == projectID }
            eligible = project?.status == .active && project?.repeating == false &&
                project?.completedByChildren == false
        }
        let level = LocalTaskTree.Rule.rootDepth + hierarchy.ancestors.count
        eligible = eligible && hierarchy.ancestors.allSatisfy { writable($0, asParent: true) }

        var members = [root.id: root]
        var visible = [FocusChildrenHierarchy.Row]()
        var open = Set<UUID>(), toggle = Set<UUID>()
        if eligible, level < PlanPolicy.maxDepth, writable(root, asParent: true) { open.insert(root.id) }
        for row in hierarchy.rows {
            try Task.checkCancellation()
            guard work.includes(row.item), row.item.project?.id == root.project?.id else { throw PlanWorkScope.outside }
            // Never expose the title of a hidden parent or promote its
            // descendants into a different customer branch.
            guard members[row.parentID] != nil, customer?.includes(row.item) != false else { continue }
            visible.append(row)
            members[row.id] = row.item
            guard open.contains(row.parentID) else { continue }
            if !row.hasChildren, writable(row.item, asParent: false) { toggle.insert(row.id) }
            if level + row.depth + LocalTaskTree.Rule.rootDepth < PlanPolicy.maxDepth,
               writable(row.item, asParent: true) { open.insert(row.id) }
        }
        records = members
        rows = visible
        parents = capacity.allows(remote: remote) ? open : []
        leaves = remote && !linksAvailable ? [] : toggle
    }
}
