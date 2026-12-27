import Foundation
import IsleCore

/// Derive ownership from the full plan. Filtering items first would conceal
/// a second project, an unresolved receipt or an out-of-scope attachment.
struct MeetingBriefSourceOwnership {
    let projects: [EntryKey: Set<String>]
    private let anchors: [EntryKey: [MeetingActionAnchor]]

    init(saved: [EntryKey: String], ledger: MeetingActionLedger, customer: OmniCustomerScope,
         catalog: OmniCatalog, work: PlanWorkScope, documents: [String: [EntryKey]],
         items: [PlanItem], links: [TaskLink], lastSync: Date?) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, links.count <= TaskLinkArchivePolicy.maxItems,
              saved.count <= MeetingNotePolicy.maxEntries else { throw PlanArchivePolicy.full }
        try PlanPolicy.validateDate(lastSync)
        try catalog.validate(items: items)
        try LocalTaskTree.check(items)
        let scope = try MeetingTaskScope(catalog: catalog, work: work, customerID: customer.folderID)
        guard let branch = try scope.directory?.resolve(customer) else { throw OmniFolderIndex.unavailable }
        // A dropped project remains in the directory and retains its links.
        // It must veto a shared note just like any other excluded project.
        let dropped = catalog.projects.lazy.filter { $0.status == .dropped }.map(\.id)
        let eligible = branch.projectIDs.subtracting(dropped)
        var claimed = [EntryKey: Set<String>](), rejected = Set<EntryKey>()
        for (project, keys) in documents {
            try Task.checkCancellation()
            for key in keys where saved[key] != nil {
                guard eligible.contains(project) else { rejected.insert(key); continue }
                if branch.tagID == nil { claimed[key, default: []].insert(project) }
            }
        }

        var receipts = [String: TaskLink](), linkIDs = Set<UUID>()
        for link in links {
            try Task.checkCancellation()
            try link.validate()
            guard linkIDs.insert(link.id).inserted else { throw TaskLinkArchivePolicy.duplicateID }
            guard let id = link.remoteID else { rejected.insert(link.key); continue }
            guard receipts.updateValue(link, forKey: id) == nil else { throw TaskLinkArchivePolicy.duplicateID }
        }

        var identities = [UUID: PlanItem](), ids = Set<UUID>(), remote = [String: PlanItem]()
        var remaining = MaterialPolicy.total
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            remaining -= item.materials?.count ?? .zero
            guard remaining >= .zero else { throw MaterialPolicy.limit }
            guard ids.insert(item.id).inserted, identities.updateValue(item, forKey: item.reviewIdentity) == nil
            else { throw PlanArchivePolicy.invalidSync }
            if let id = item.remoteID {
                guard remote.updateValue(item, forKey: id) == nil else { throw PlanArchivePolicy.invalidSync }
            }
            for key in item.documentKeys where saved[key] != nil {
                guard branch.includes(item), let project = item.project?.id, eligible.contains(project) else {
                    rejected.insert(key)
                    continue
                }
                if item.origin == .omniFocus {
                    guard let id = item.remoteID, lastSync != nil, catalog.completionStates?[id] != nil,
                          ExistingTaskLink.isCurrent(id, catalog: catalog),
                          item.key != key || receipts[id]?.key == key else {
                        rejected.insert(key)
                        continue
                    }
                }
                claimed[key, default: []].insert(project)
            }
        }

        for (id, link) in receipts where saved[link.key] != nil {
            try Task.checkCancellation()
            guard let item = remote[id], item.key == link.key, item.anchor == link.anchor,
                  link.status != .missing, let observed = link.observedAt, let lastSync, lastSync >= observed
            else { rejected.insert(link.key); continue }
        }

        // A binding narrows an existing task association. A reservation, a
        // different execution or a moved project never authorizes a note.
        var byOccurrence = [String: EntryKey](), positions = [EntryKey: [MeetingActionAnchor]]()
        for (key, occurrence) in saved {
            guard byOccurrence.updateValue(key, forKey: occurrence) == nil else { throw MeetingNotePolicy.stale }
        }
        for row in ledger.rows {
            try Task.checkCancellation()
            guard saved[row.key] == row.occurrence else {
                rejected.insert(row.key)
                if let other = byOccurrence[row.occurrence] { rejected.insert(other) }
                continue
            }
            guard row.state == .bound, let identity = row.reviewIdentity, let item = identities[identity],
                  item.key == row.key, row.references(item, receipts: receipts),
                  let project = row.projectID, project == item.project?.id, eligible.contains(project),
                  row.customerID == nil || row.customerID == customer.folderID,
                  try scope.folderPath(for: project) == row.folderPath else {
                rejected.insert(row.key)
                continue
            }
            positions[row.key, default: []].append(row.anchor)
        }
        for key in rejected { claimed.removeValue(forKey: key) }
        projects = claimed
        anchors = positions
    }

    func verified(_ entry: Entry) throws -> Bool {
        guard projects[entry.id] != nil else { return false }
        guard let expected = anchors[entry.id] else { return true }
        let actions = try MeetingActionLocator.parse(entry.doc.body)
        return try MeetingActionLocator.resolve(expected, in: actions).allSatisfy {
            if case .exact = $0 { return true }
            return false
        }
    }
}

private extension MeetingActionBinding {
    func references(_ item: PlanItem, receipts: [String: TaskLink]) -> Bool {
        switch task {
        case .local(let id):
            return item.origin == .local && item.id == id
        case .remote(let linkID, let id):
            guard let id else { return false }
            return item.origin == .omniFocus && item.remoteID == id && receipts[id]?.id == linkID
        }
    }
}
