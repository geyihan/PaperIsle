import Foundation
import IsleCore

/// A binding may still name the inbox or an earlier project while its task
/// is already part of the project being closed. Check both directions.
struct CloseoutCompletionMeetings: Sendable {
    private let project: String
    private let lastSync: Date
    let folders: [String]
    private let customers: Set<String>
    private var members = [UUID: PlanItem]()
    private var memberIDs = Set<UUID>()
    private var remote = Set<String>()
    private var backlinks = [UUID: TaskLink]()
    private var unresolved = [UUID: EntryKey]()

    init(project: String, items: [PlanItem], links: [TaskLink], work: PlanWorkScope,
         catalog: OmniCatalog, lastSync: Date) throws {
        guard items.count <= PlanPolicy.maxItems, links.count <= TaskLinkArchivePolicy.maxItems,
              SOPRun.validID(project) else { throw CloseoutUI.completionBlocked }
        try PlanPolicy.validateDate(lastSync)
        let scope = try MeetingTaskScope(catalog: catalog, work: work)
        guard let path = try scope.folderPath(for: project) else { throw CloseoutUI.completionBlocked }
        self.project = project
        self.lastSync = lastSync
        folders = path
        customers = Set(path.filter { scope.directory?.label(for: $0) != nil })
        for item in items where item.project?.id == project {
            try Task.checkCancellation()
            guard memberIDs.insert(item.id).inserted, members.updateValue(item, forKey: item.reviewIdentity) == nil,
                  item.remoteID.map({ remote.insert($0).inserted }) ?? true else { throw ProjectExit.blocked }
        }
        for link in links {
            try Task.checkCancellation()
            if let receipt = link.remoteID {
                if remote.contains(receipt) { backlinks[link.id] = link }
            } else {
                unresolved[link.id] = link.key
            }
        }
    }

    private func concernsProject(_ row: MeetingActionBinding) -> Bool {
        if row.projectID == project { return true }
        if let instance = row.reviewIdentity, members[instance] != nil || memberIDs.contains(instance) { return true }
        switch row.task {
        case .local(let id): return memberIDs.contains(id) || members[id] != nil
        case let .remote(link, receipt): return backlinks[link] != nil || receipt.map(remote.contains) == true
        }
    }

    func verify(home: URL) throws {
        let ledger = try MeetingActionLedger(home: home)
        var pending = unresolved
        var saved: [EntryKey: String]?
        for row in ledger.rows {
            try Task.checkCancellation()
            guard concernsProject(row) else {
                // Only an explicit reservation for another project can rule
                // out an otherwise unidentifiable pending outbox entry.
                if row.projectID != nil, row.state == .reserved, case .remote(let link, nil) = row.task,
                   pending[link] == row.key { pending.removeValue(forKey: link) }
                continue
            }
            guard row.state == .bound, row.projectID == project, row.folderPath == folders,
                  row.customerID.map(customers.contains) ?? true,
                  let identity = row.reviewIdentity, let member = members[identity],
                  !member.missing, member.key == row.key else { throw CloseoutUI.completionPending }
            switch row.task {
            case .local(let id):
                guard member.origin == .local, member.id == id, id == identity else { throw CloseoutUI.completionPending }
            case let .remote(linkID, receipt):
                // A later full sync can restore a previously missing task.
                // A simultaneous or newer missing observation remains unsafe.
                guard let receipt, member.origin == .omniFocus, member.remoteID == receipt,
                      let link = backlinks[linkID], link.key == row.key, link.remoteID == receipt,
                      link.anchor == member.anchor, let status = link.status, let observed = link.observedAt,
                      lastSync > observed || (lastSync == observed && status != .missing)
                else { throw CloseoutUI.completionPending }
            }
            // Check the occurrence registration without loading meeting text.
            if saved == nil { saved = try MeetingBook(home: home).briefBindings().saved }
            guard saved?[row.key] == row.occurrence else { throw CloseoutUI.completionPending }
        }
        guard pending.isEmpty else { throw CloseoutUI.completionPending }
        try ledger.check()
    }
}
