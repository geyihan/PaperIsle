import Foundation
import IsleCore
import OSLog

/// Inspect every association before exposing any document. A filtered project
/// page cannot reveal that a second, hidden project also uses the same key.
struct DossierEvidenceOwnership: Sendable {
    let keys: Set<EntryKey>
    let saved: [EntryKey: String]
    private let anchors: [EntryKey: [MeetingActionAnchor]]

    init(projectID: String, folderID: String?, sources: CustomerSources, catalog: OmniCatalog,
         work: PlanWorkScope, documents: [String: [EntryKey]], items: [PlanItem], links: [TaskLink],
         lastSync: Date, registry: MeetingBriefSourceIndex) throws {
        try Task.checkCancellation()
        guard TaskLinkPolicy.validID(projectID), folderID.map(TaskLinkPolicy.validID) ?? (sources == .omni)
        else { throw PlanPolicy.invalid }
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard links.count <= TaskLinkArchivePolicy.maxItems else { throw TaskLinkArchivePolicy.full }
        try PlanPolicy.validateDate(lastSync)
        try CustomerWorkbenchDocuments.validate(documents: documents, shelves: [], indexes: [:])
        try catalog.validate(items: items)
        try LocalTaskTree.check(items)
        let scope = try MeetingTaskScope(catalog: catalog, work: work, customerID: folderID)
        guard let path = try scope.folderPath(for: projectID) else { throw PlanWorkScope.outside }

        var claimed = Set(documents[projectID] ?? []), rejected = Set<EntryKey>()
        for (other, keys) in documents where other != projectID {
            try Task.checkCancellation()
            rejected.formUnion(keys)
        }

        var receipts = [String: TaskLink](), linkIDs = Set<UUID>(), counts = [EntryKey: Int]()
        var pending = [EntryKey: Set<String>]()
        for link in links {
            try Task.checkCancellation()
            try link.validate()
            guard linkIDs.insert(link.id).inserted else { throw TaskLinkArchivePolicy.duplicateID }
            counts[link.key, default: .zero] += 1
            guard counts[link.key, default: .zero] <= TaskLinkPolicy.maxPerDocument else {
                throw TaskLinkArchivePolicy.documentFull
            }
            guard let id = link.remoteID else {
                guard pending[link.key, default: []].insert(Organization.key(link.title)).inserted else {
                    throw TaskLinkArchivePolicy.pending
                }
                rejected.insert(link.key)
                continue
            }
            guard receipts.updateValue(link, forKey: id) == nil else { throw TaskLinkArchivePolicy.duplicateID }
            guard let observed = link.observedAt, lastSync >= observed else {
                rejected.insert(link.key)
                continue
            }
        }

        var ids = Set<UUID>(), instances = [UUID: PlanItem](), remoteIDs = Set<String>()
        var remaining = MaterialPolicy.total
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            remaining -= item.materials?.count ?? .zero
            guard remaining >= .zero else { throw MaterialPolicy.limit }
            guard ids.insert(item.id).inserted, instances.updateValue(item, forKey: item.reviewIdentity) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
            if let id = item.remoteID {
                guard remoteIDs.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
                // Only primary links require receipts. Supplements are plan
                // records and can stand on their own for a verified instance.
                let receipt = receipts[id]
                // A full sync may recover a previously missing or dropped task.
                // A simultaneous conflicting observation cannot prove recovery.
                let conflict = receipt?.observedAt == lastSync && receipt?.status != ExistingTaskLink.status(item)
                if receipt?.key != item.key || receipt?.anchor != item.anchor || conflict {
                    if let key = item.key { rejected.insert(key) }
                    if let key = receipt?.key { rejected.insert(key) }
                }
                guard item.key != nil || item.materials != nil else { continue }
                guard catalog.completionStates?[id] != nil,
                      ExistingTaskLink.isCurrent(id, catalog: catalog) else {
                    rejected.formUnion(item.documentKeys)
                    continue
                }
            }
            guard item.project?.id == projectID, sources.includes(item.origin),
                  !item.missing, item.status.countsAsWork else {
                rejected.formUnion(item.documentKeys)
                continue
            }
            claimed.formUnion(item.documentKeys)
        }
        // A receipt with no corresponding task also vetoes a direct link.
        for (id, receipt) in receipts where !remoteIDs.contains(id) { rejected.insert(receipt.key) }

        // A binding restricts an existing project association. Unknown paths
        // cannot match the verified empty path of a root project.
        let bindings = try registry.projectBindings()
        var byOccurrence = [String: EntryKey](), positions = [EntryKey: [MeetingActionAnchor]]()
        for (key, occurrence) in bindings.saved {
            guard byOccurrence.updateValue(key, forKey: occurrence) == nil else { throw MeetingNotePolicy.stale }
        }
        rejected.formUnion(registry.excluded.subtracting(bindings.saved.keys))
        for action in bindings.actions {
            try Task.checkCancellation()
            guard bindings.saved[action.key] == action.occurrence else {
                rejected.insert(action.key)
                if let other = byOccurrence[action.occurrence] { rejected.insert(other) }
                continue
            }
            guard action.state == .bound, action.projectID == projectID, action.folderPath == path,
                  action.customerID.map({ folderID == nil ? path.contains($0) : folderID == $0 }) ?? true,
                  let identity = action.reviewIdentity, let item = instances[identity],
                  item.project?.id == projectID, item.key == action.key,
                  Self.matches(action.task, item: item, receipts: receipts) else {
                rejected.insert(action.key)
                continue
            }
            positions[action.key, default: []].append(action.anchor)
        }
        claimed.subtract(rejected)
        try Task.checkCancellation()
        keys = claimed
        saved = bindings.saved.filter { claimed.contains($0.key) }
        anchors = positions
        PlanArchivePolicy.log.debug("Verified dossier document ownership, count \(claimed.count, privacy: .public)")
    }

    private static func matches(_ task: MeetingActionTask, item: PlanItem, receipts: [String: TaskLink]) -> Bool {
        switch task {
        case .local(let id):
            return item.origin == .local && item.id == id
        case .remote(let link, let id):
            guard let id else { return false }
            return item.origin == .omniFocus && item.remoteID == id && receipts[id]?.id == link
        }
    }

    func verified(_ entry: Entry) throws -> Bool {
        guard keys.contains(entry.id) else { return false }
        guard let expected = anchors[entry.id] else { return true }
        let actions = try MeetingActionLocator.parse(entry.doc.body)
        return try MeetingActionLocator.resolve(expected, in: actions).allSatisfy {
            if case .exact = $0 { return true }
            return false
        }
    }
}
