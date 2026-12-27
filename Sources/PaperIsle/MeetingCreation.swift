import Foundation
import IsleCore
import OSLog

/// One attempt owns one immutable ledger revision. The title is used only to
/// check the receipt in memory. The ledger keeps the source fingerprints.
struct MeetingCreation: Sendable {
    private typealias Rule = MeetingActionLedgerPolicy
    private let ledger: MeetingActionLedger
    private let reservation: MeetingActionBinding
    private let title: String
    private let knownTasks: Set<String>
    private let checkPlan: @Sendable () throws -> Void
    private let checkLinks: @Sendable () throws -> Void

    @MainActor static func reserve(meeting: Meeting, key: EntryKey, body: String,
                                   action: MeetingActions.Action, task: MeetingActionTask,
                                   projectID: String?, customerID: String? = nil,
                                   store: PlanStore, home: URL) throws -> Self {
        try Task.checkCancellation()
        guard home == store.reportHome, action.id > .zero, action.id <= PlanPolicy.maxMarkdownLine,
              projectID.map(SOPRun.validID) ?? true, customerID.map(SOPRun.validID) ?? true
        else { throw Rule.stale }
        try TaskLinkPolicy.validateTitle(action.title)
        let scope = try MeetingTaskScope(catalog: store.catalog, work: store.preferences.workScope,
                                         customerID: customerID)
        let path = try scope.folderPath(for: projectID)
        if let projectID, !scope.activeProjectIDs.contains(projectID) { throw PlanWorkScope.outside }

        let ledger = try MeetingActionLedger(home: home)
        let anchor = try availableAnchor(action, body: body, key: key, ledger: ledger)
        var known = Set<String>()
        switch task {
        case .local(let id):
            guard !store.items.contains(where: { $0.id == id || $0.reviewIdentity == id })
            else { throw Rule.duplicate }
        case .remote(let id, let receipt):
            guard receipt == nil, !store.taskLinks.items.contains(where: { $0.id == id })
            else { throw Rule.duplicate }
            known.formUnion(store.catalog?.taskIDs ?? [])
            known.formUnion(store.items.compactMap(\.remoteID))
            known.formUnion(store.taskLinks.items.compactMap(\.remoteID))
            for row in ledger.rows {
                if case .remote(_, let id?) = row.task { known.insert(id) }
            }
        }
        let row = MeetingActionBinding(occurrence: meeting.id, key: key, anchor: anchor, task: task,
                                       projectID: projectID, folderPath: path, customerID: customerID)
        let version = store.generation
        let reserved = try ledger.insert(row) {
            try Task.checkCancellation()
            try store.checkRevision(version)
            try store.taskLinks.checkRevision()
        }
        return Self(ledger: reserved, reservation: row, title: action.title, knownTasks: known,
                    checkPlan: store.reviewRevisionCheck(), checkLinks: store.taskLinks.reviewRevisionCheck())
    }

    static func availableAnchor(_ action: MeetingActions.Action, body: String, key: EntryKey,
                                        ledger: MeetingActionLedger) throws -> MeetingActionAnchor {
        let rows = try MeetingActionLocator.parse(body)
        guard let selected = rows.first(where: { $0.id == action.id }), !selected.checked,
              selected.title.utf8.elementsEqual(action.title.utf8) else { throw MeetingActionPolicy.changed }
        guard !selected.anchor.duplicate else { throw Rule.duplicate }
        let previous = ledger.rows.filter { $0.key == key }
        let matches = try MeetingActionLocator.resolve(previous.map(\.anchor), in: rows)
        for match in matches {
            switch match {
            case .exact(let row), .candidate(let row):
                guard row.id != selected.id else { throw Rule.duplicate }
            case .missing, .ambiguous:
                // A renamed or moved action may be the one being submitted.
                // Resolve it explicitly before attempting another creation.
                throw Rule.duplicate
            }
        }
        return selected.anchor
    }

    /// The caller checks the plan and the outbox specific to this phase. A
    /// successful outbox reservation itself advances the task-link baseline.
    func check() throws {
        try ledger.check()
    }

    private func validateReceipt(_ id: String) throws {
        guard case .remote(_, nil) = reservation.task, SOPRun.validID(id), !knownTasks.contains(id)
        else { throw TaskLinkArchivePolicy.invalidID }
    }

    func checkReceipt(_ id: String) throws {
        try validateReceipt(id)
        // The outbox is the durable record of the host's reply. A concurrent
        // plan edit must not erase that reply. The ledger still rechecks the
        // frozen plan before binding and cannot adopt a new task implicitly.
        try check()
    }

    /// Do not re-test cancellation after a write. Record only the saved
    /// receipt and keep the other archive pinned to the preflight revision.
    @MainActor func commit(store: PlanStore) throws {
        guard store.reportHome == ledger.home else { throw Rule.stale }
        var bound = reservation
        switch reservation.task {
        case .local(let id):
            guard let item = store.items.first(where: { $0.id == id }), item.origin == .local,
                  item.key == reservation.key, item.anchor == nil, item.reviewIdentity == id,
                  item.title.utf8.elementsEqual(title.utf8), item.project?.id == reservation.projectID
            else { throw Rule.stale }
            bound.reviewIdentity = item.reviewIdentity
        case .remote(let id, _):
            guard let link = store.taskLinks.items.first(where: { $0.id == id }),
                  link.key == reservation.key, link.anchor == nil, link.snapshotAt == nil,
                  link.title.utf8.elementsEqual(title.utf8), let receipt = link.remoteID,
                  link.status == .open else { throw Rule.stale }
            try validateReceipt(receipt)
            // Only an explicit review after synchronization can identify the
            // execution instance. The link UUID is not a review identity.
            bound.task = .remote(linkID: id, remoteID: receipt)
        }
        bound.state = .bound
        let version = store.generation
        _ = try ledger.update(bound, replacing: reservation) {
            switch reservation.task {
            case .local:
                guard store.taskLinks.issue == nil else { throw TaskLinkArchivePolicy.unavailable }
                try checkLinks()
                try store.checkRevision(version)
            case .remote:
                guard store.issue == nil else { throw PlanArchivePolicy.unavailable }
                try checkPlan()
                try store.taskLinks.checkRevision()
            }
        }
    }

    /// Called only after a failed local save or a proven pre-dispatch failure.
    /// A remote failure may already have written and removed its outbox row.
    @MainActor func cancelIfUnsent(store: PlanStore) {
        do {
            guard store.reportHome == ledger.home, store.issue == nil, store.taskLinks.issue == nil
            else { throw Rule.stale }
            _ = try ledger.unlink(reservation) {
                try checkPlan()
                switch reservation.task {
                case .local(let id):
                    guard !store.items.contains(where: { $0.id == id }) else { throw Rule.stale }
                    try checkLinks()
                case .remote(let id, _):
                    guard !store.taskLinks.items.contains(where: { $0.id == id }) else { throw Rule.stale }
                    try store.taskLinks.checkRevision()
                }
            }
        } catch {
            MeetingPolicy.log.warning("Retained meeting reservation after uncertain rollback")
        }
    }
}
