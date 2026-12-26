import Foundation
import IsleCore

/// A vertical drop changes the project, never the day or origin.
struct GanttRegroup {
    let item: PlanItem
    let project: PlanFacet?
    let version: UUID

    var description: String {
        let destination = project?.fullName ?? PlanGroup.project.unassigned
        let detach = item.localParentID == nil ? "" : "此任务将移到目标项目的顶层。"
        return "将「\(item.title)」移到「\(destination)」，保留原排期。\(detach)"
    }

    @MainActor
    init(item: PlanItem, key: String, version: UUID, store: PlanStore, omniEnabled: Bool) throws {
        try store.checkRevision(version)
        let catalog = omniEnabled ? store.catalog : nil
        let work = try store.preferences.workScope.resolve(catalog: catalog)
        guard store.items.contains(item), work.includes(item),
              GanttMove.Access(catalog: catalog, items: store.items).canMove(item),
              key != GanttProjection.projectKey(for: item) else { throw PlanArchivePolicy.stale }
        if key == GanttProjection.unassignedKey(for: item.origin) {
            project = nil
        } else {
            let remote = try catalog?.projectFacets().first { $0.id == key }
            let other = store.items.first { !$0.missing && $0.status.countsAsWork && $0.project?.id == key &&
                (omniEnabled || $0.origin != .omniFocus) }?.project
            guard let facet = remote ?? other, item.origin != .omniFocus || remote != nil else {
                throw OmniWritePolicy.invalidChoice
            }
            project = facet
        }
        guard work.allowsProject(project?.id) else { throw PlanWorkScope.outside }
        self.item = item
        self.version = version
    }

    @MainActor
    func saveLocal(in store: PlanStore) throws {
        guard item.origin != .omniFocus else { throw PlanArchivePolicy.remoteOnly }
        try store.checkRevision(version)
        var next = item
        next.project = project
        next.localParentID = nil
        try store.save(next, replacing: item)
    }

    @MainActor
    func remoteDraft(in store: PlanStore) throws -> OmniEditDraft {
        guard item.origin == .omniFocus else { throw PlanPolicy.invalid }
        try store.checkRevision(version)
        let work = try store.preferences.workScope.resolve(catalog: store.catalog)
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items,
                                      version: version, work: work)
        draft.selectProject(project?.id)
        _ = try draft.change()
        return draft
    }
}

extension GanttListing {
    func dropProject(at row: Int, for item: PlanItem) -> PlanBucket? {
        guard lines.indices.contains(row) else { return nil }
        let key: String
        switch lines[row] {
        case .project(let project, _): key = project.id
        case .task(let task, _): key = GanttProjection.projectKey(for: task.item)
        }
        let other: PlanOrigin = item.origin == .omniFocus ? .local : .omniFocus
        guard key != GanttProjection.unassignedKey(for: other),
              key != GanttProjection.projectKey(for: item) else { return nil }
        return buckets.first { $0.id == key }
    }
}
