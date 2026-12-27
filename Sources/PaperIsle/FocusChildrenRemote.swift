import AppKit
import Foundation
import IsleCore

/// For both actions the execution route binds project, folder path and exact
/// remote fields. A child may be added to an existing group, but completing a
/// group, advancing a series or completing its parent is never authorized.
struct FocusChildrenRemote {
    let draft: OmniEditDraft
    private let parents: [OmniTarget]
    private let customer: OmniCustomerScope?
    private let scopedParents: Set<String>
    private let work: PlanWorkScope

    @MainActor init(_ item: PlanItem, title: String?, store: PlanStore,
                    root: PlanItem, context: FocusChildrenScope) throws {
        try store.checkRevision(store.generation)
        let index = try OmniTarget.Index(store)
        guard index.current[root.id] == root else { throw PlanArchivePolicy.stale }
        let branch = try context.resolve(root: root, catalog: index.catalog, work: index.work)
        guard branch?.includes(item) != false else { throw OmniFolderIndex.unavailable }
        customer = context.filter.customer
        work = store.preferences.workScope
        let scope = try ExecutionScope(index: index, customer: context.filter.customer)
        let target = try index.target(item, writing: title != nil || item.status != .done)
        guard item.reviewID == nil, index.access.allows(item), !index.access.belongsToSeries(target.id),
              scope.allows(target.project), let meta = index.catalog.taskMeta?[target.id],
              meta.availability != .dropped,
              item.status == .done ? item.completed != nil && meta.availability == .completed :
                  item.status == .todo && meta.availability != .completed
        else { throw OmniAction.restricted }
        if let project = target.project {
            guard index.catalog.projects.first(where: { $0.id == project })?.completedByChildren == false
            else { throw OmniAction.restricted }
        }

        let series = WeekIdentities.series(in: store.items)
        guard !series.contains(target.id) else { throw OmniAction.restricted }
        var tasks = [String: PlanItem]()
        for candidate in index.current.values {
            guard let id = candidate.remoteID, tasks.updateValue(candidate, forKey: id) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
        }
        var chain = [OmniTarget]()
        var scoped = Set<String>(), reachedRoot = false
        var cursor = title == nil ? target.parent : target.id
        while let id = cursor {
            guard chain.count + LocalTaskTree.Rule.rootDepth < PlanPolicy.maxDepth,
                  let parent = tasks[id], parent.reviewID == nil, !series.contains(id),
                  parent.status == .todo, parent.project?.id == target.project,
                  let info = index.catalog.taskMeta?[id], info.completedByChildren == false,
                  info.availability != .dropped, info.availability != .completed else { throw OmniAction.restricted }
            let upper = try index.target(parent)
            if !reachedRoot {
                guard branch?.includes(parent) != false else { throw OmniFolderIndex.unavailable }
                scoped.insert(id)
                reachedRoot = parent == root
            }
            chain.append(upper)
            cursor = upper.parent
        }
        guard reachedRoot else { throw OmniWritePolicy.parent }
        parents = chain
        scopedParents = scoped

        var form = try OmniEditDraft(target: title == nil ? .edit(item) : .child(item),
                                     catalog: index.catalog, items: store.items, version: store.generation,
                                     work: index.work, execution: scope)
        if let title {
            form.values.title = try FocusChildrenSnapshot.title(title)
            if let tag = scope.tag { form.values.tagIDs = [tag] }
            guard form.id == nil, form.values.parentID == target.id else { throw OmniWritePolicy.parent }
        } else {
            guard !target.group, var expected = form.before else { throw OmniAction.restricted }
            form.routineRevision = target.modified
            expected.completed.toggle()
            form.values = expected
        }
        _ = try form.change()
        draft = form
    }

    /// The ordinary verification checks the receipt, exact action, source and
    /// project. Check the entire parent path before publishing the new archive.
    func verify(_ snapshot: OmniSnapshot, receipt: String) throws {
        let catalog = snapshot.catalog
        let currentWork = try work.resolve(catalog: catalog)
        let branch = try PlanFilter(customer: customer).customerResolution(in: catalog, work: currentWork)
        if let tag = branch?.tagID { try catalog.checkTagSelection([tag]) }
        func includes(_ record: OmniPlanRecord) -> Bool {
            guard currentWork.allowsProject(record.project?.id) else { return false }
            guard let branch else { return true }
            guard let project = record.project, branch.projectIDs.contains(project.id) else { return false }
            return branch.tagID.map { tag in record.tags.contains { $0.id == tag } } ?? true
        }
        guard catalog.parents[receipt] == parents.first?.id, !parents.contains(where: { $0.id == receipt }),
              let saved = snapshot.items.first(where: { $0.id == receipt }), includes(saved),
              let meta = catalog.taskMeta?[receipt], meta.availability != .dropped,
              (meta.availability == .completed) == draft.values.completed,
              catalog.completionStates?[receipt]?.modified != nil,
              saved.status == (draft.values.completed ? .completed : .open),
              !draft.values.completed || saved.completed != nil else { throw OmniSafety.unknown }
        let ids = Set(parents.map(\.id))
        let live = ids.union([receipt])
        guard !snapshot.items.contains(where: {
            TaskLinkPolicy.occurrenceSource($0.id).map(live.contains) == true
        }) else { throw OmniSafety.unknown }
        if let project = draft.values.projectID {
            guard catalog.projects.first(where: { $0.id == project })?.completedByChildren == false
            else { throw OmniSafety.unknown }
        }
        var open = Set<String>()
        for row in snapshot.items where ids.contains(row.id) {
            guard row.status == .open, row.project?.id == draft.values.projectID,
                  !scopedParents.contains(row.id) || includes(row),
                  let state = catalog.completionStates?[row.id], state.modified != nil, !state.past, !state.repeating,
                  let info = catalog.taskMeta?[row.id], info.completedByChildren == false,
                  info.availability != .dropped, info.availability != .completed, open.insert(row.id).inserted
            else { throw OmniSafety.unknown }
        }
        guard open == ids, parents.allSatisfy({ catalog.parents[$0.id] == $0.parent }) else {
            throw OmniSafety.unknown
        }
    }

    // Recheck the live parents and their automatic completion flags in the
    // *same* host call as the standard edit. No identifiers enter source code.
    private struct Payload: Encodable {
        let change: String
        let parents: [OmniTarget]
        let tag: String?
        let scopedParents: Set<String>
    }

    static let expression = #"""
    function focusChild(packet) {
        \#(OmniTarget.checks)
        \#(OmniTaskWriteScript.expression)
        const reject = () => JSON.stringify({failure:'stale'})
        // Completion leaves the tag list unchanged. The ordinary edit only
        // validates ancestors of newly assigned tags, so check the customer
        // tag here even when the task's own revision stayed unchanged.
        function scopedTag(tag) {
            if (key(tag) !== packet.tag) return false
            let depth = 0
            for (let current = tag; current !== null; current = current.parent) {
                if (++depth > \#(PlanPolicy.maxDepth) || current.status == null ||
                    (current.status !== Tag.Status.Active && current.status !== Tag.Status.OnHold)) return false
            }
            return true
        }
        let change
        try {
            change = JSON.parse(packet.change)
            if (!change.execution || !Array.isArray(packet.parents) || packet.parents.length === 0 ||
                packet.parents.length >= \#(PlanPolicy.maxDepth)) return reject()
            const tagged = new Set(packet.scopedParents)
            if (packet.tag != null && (!tagged.size || !change.after.tagIDs.includes(packet.tag) ||
                (change.id != null && !lookup(change.id).tags.some(scopedTag)))) return reject()
            // A second client may have taken the final slot since the last
            // snapshot. Count the same task rows as the full reader.
            if (change.id == null) {
                const live = flattenedTasks
                if (live.length > \#(PlanPolicy.maxRemote + OmniCatalog.maxProjects)) return reject()
                let count = 0
                for (const task of live) {
                    if (task.project === null && ++count >= \#(PlanPolicy.maxRemote)) return reject()
                }
            }
            let id = change.after.parentID
            for (const row of packet.parents) {
                if (id !== row.id || present(row.project) !== present(change.after.projectID)) return reject()
                const node = lookup(id)
                if (!resolve(node, row, true) || node.completedByChildren !== false) return reject()
                if (packet.tag != null && tagged.has(id) && !node.tags.some(scopedTag)) return reject()
                const project = node.containingProject
                if (project && project.completedByChildren !== false) return reject()
                id = row.parent
            }
            if (id != null) return reject()
        } catch (_) { return reject() }
        return edit(change)
    }
    """#

    var encodePayload: @Sendable (Data) throws -> Data {
        { [parents, scopedParents, tag = customer?.tagID] bytes in
            guard let change = String(data: bytes, encoding: .utf8),
                  let payload = try? OmniAutomation.Clock.encode(Payload(change: change, parents: parents,
                                                                         tag: tag, scopedParents: scopedParents))
            else { throw TaskNotCreated(OmniAction.unsupported.message) }
            return payload
        }
    }

    var writer: OmniTaskWriter {
        OmniTaskWriter { [encodePayload] bytes in
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) != nil
            else { throw TaskNotCreated(OmniAction.unsupported.message) }
            return try OmniFocusScript.run(encodePayload(bytes), source: OmniTaskWriteScript.program(Self.expression))
        }
    }
}
