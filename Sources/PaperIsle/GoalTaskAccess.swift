import Foundation
import IslePlanning

/// Task lists, report snapshots and pickers must apply the same access rules.
/// Missing tasks can still be represented as missing in a snapshot, but the UI
/// never presents their cached title as an actionable item.
enum GoalTaskAccess {
    static func allows(_ item: PlanItem, scope: PlanWorkScope.Resolution,
                       omniEnabled: Bool, mountedLibraryIDs: Set<UUID>?) -> Bool {
        guard scope.includes(item), item.origin != .omniFocus || omniEnabled else { return false }
        if let mountedLibraryIDs, let key = item.key { return mountedLibraryIDs.contains(key.library) }
        return true
    }

    @MainActor
    static func visibleItems(model: Workspace, store: PlanStore) -> [PlanItem] {
        let enabled = model.omniEnabled
        guard store.issue == nil,
              let scope = try? store.preferences.workScope.resolve(catalog: enabled ? store.catalog : nil),
              !scope.unavailable else { return [] }
        let mounted = Set(model.shelves.map(\.id))
        return store.items.filter {
            !$0.missing && allows($0, scope: scope, omniEnabled: enabled, mountedLibraryIDs: mounted)
        }
    }
}
