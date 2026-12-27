import Foundation
import IsleCore
import OSLog

/// The sheet holds one immutable edition. A choice is meaningful only in that
/// edition, including its task, calendar, permissions and local archive versions.
struct MeetingReconciliation: Sendable {
    enum Status: Sendable {
        case bound, claimable, moved, pending, missing, replaced, restricted, unsynced, orphaned
    }

    /// Only a previously confirmed reference can be retired. None of these
    /// proofs establish a link to the currently active execution.
    enum RemoteUnlink: Sendable {
        case detached, historical, refreshed
    }

    enum Action: Equatable, Sendable {
        case claim(UUID), relocate(UUID, line: Int), unlink(UUID), release(UUID)

        var id: UUID {
            switch self {
            case let .claim(id), let .relocate(id, _), let .unlink(id), let .release(id): return id
            }
        }
    }

    struct Row: Identifiable, Equatable, Sendable {
        let id: UUID
        let line: Int
        let location: MeetingActionLocator.Resolution
        let remote: Bool
        let status: Status
        let taskTitle: String?
        let project: String?
        let instance: UUID?
        let choices: [MeetingActionLocator.Row]
        var deletedLocal = false
        var remoteUnlink: RemoteUnlink?
        var canUnlink: Bool {
            if status == .bound { return true }
            if !remote { return (status == .missing && deletedLocal) || (status == .moved && instance != nil) }
            return (status == .missing || status == .replaced) && remoteUnlink != nil && instance != nil
        }
    }

    private let index: Index
    private let meeting: Meeting
    private let checkGrant: @Sendable () throws -> Void
    private let verifyEvent: @Sendable () throws -> Void
    let states: [UUID: MeetingActionState]
    let synced: Date?
    let writable: Bool
    let editing: Bool
    private let files: WorkspaceFiles
    private let book: MeetingBook
    private let source: SOPSource
    private let stamp: MaterialReviewStamp
    private let permit: OmniAutomation.Permit
    private let linksDigest: Data
    private let checkPlan: @Sendable () throws -> Void
    private let checkLinks: @Sendable () throws -> Void
    var rows: [Row] { index.rows }

    @MainActor static func load(model: Workspace, key: EntryKey, meeting: Meeting, request: MeetingRequest,
                                book: MeetingBook) async throws -> Self {
        try await load(model: model, key: key, meeting: meeting, book: book,
                       checkGrant: { try request.check() }, verifyEvent: {
            guard try request.read().contains(meeting) else { throw MeetingPolicy.unavailable }
        })
    }

    /// Keep a live calendar check separate from the slow event lookup. This
    /// also lets the integration tests exercise a moving synthetic occurrence.
    @MainActor static func load(model: Workspace, key: EntryKey, meeting: Meeting, book: MeetingBook,
                                checkGrant: @escaping @Sendable () throws -> Void,
                                verifyEvent: @escaping @Sendable () throws -> Void) async throws -> Self {
        try checkGrant()
        let stamp = MaterialReviewStamp(model, customer: nil)
        let store = model.plans, permit = model.omniRefresh.permit
        guard stamp.ready, !model.taskTransfer.busy, model.taskLinks.issue == nil,
              book.home == model.files.home, store.reportHome == book.home,
              let note = book[meeting], note.key == key, note.draft == nil,
              let entry = model.materialEntry(key), CitationDocument(entry: entry).stable,
              !stamp.blocked.contains(key.library) else { throw MeetingActionPolicy.changed }
        let source = try SOPSource(entry)
        try source.check(model)
        let files = model.files, items = store.items, work = store.preferences.workScope
        // An empty saved plan after removing its last task differs from a lost
        // plan archive. The same baseline is checked again under the ledger lock.
        let hasPlanArchive = !items.isEmpty || store.reportDigest != ReportSourceStamp.digest(nil)
        let directory = stamp.enabled ? store.catalog : nil, synced = store.lastSync
        // An otherwise empty local reservation still needs the second archive
        // checked for an existing outbox entry, including when OmniFocus is off.
        let links = model.taskLinks.items, digest = model.taskLinks.reportDigest
        let checkPlan = store.reviewRevisionCheck(), checkLinks = model.taskLinks.reviewRevisionCheck()
        let (index, states) = try await MaterialReviewPage.background {
            try stamp.checkAccess(files)
            try verifyEvent()
            try book.check()
            try stamp.checkAccess(files)
            try source.verifyDisk(home: files.home)
            let ledger = try MeetingActionLedger(home: files.home)
            let index = try Index(ledger: ledger, key: key, occurrence: meeting.id, body: source.body,
                                  items: items, links: links, catalog: directory, work: work,
                                  lastSync: synced, enabled: stamp.enabled, hasPlanArchive: hasPlanArchive)
            try checkPlan()
            try checkLinks()
            try ledger.check()
            try stamp.checkAccess(files)
            return (index, try MeetingActionState.all(rows: index.rows, items: items, catalog: directory))
        }
        let editing = model.editor(for: key) != nil
        let page = Self(index: index, meeting: meeting, checkGrant: checkGrant, verifyEvent: verifyEvent,
                        states: states, synced: stamp.enabled ? synced : nil, writable: entry.mode.writable && !editing,
                        editing: editing, files: files,
                        book: book, source: source,
                        stamp: stamp, permit: permit, linksDigest: digest, checkPlan: checkPlan, checkLinks: checkLinks)
        try page.checkWindow(model)
        MeetingPolicy.log.debug("Loaded meeting action references for manual review")
        return page
    }

    @MainActor private func checkWindow(_ model: Workspace) throws {
        try checkGrant()
        guard stamp.ready, stamp == MaterialReviewStamp(model, customer: nil), book.home == model.files.home,
              editing == (model.editor(for: source.key) != nil),
              !model.taskTransfer.busy, model.taskLinks.issue == nil, linksDigest == model.taskLinks.reportDigest,
              !stamp.enabled || (permit.current && permit.identity == model.omniRefresh.permit.identity)
        else { throw MeetingActionLedgerPolicy.stale }
        try source.check(model)
    }

    @MainActor func current(_ model: Workspace) -> Bool {
        do {
            try checkWindow(model)
            return true
        } catch { return false }
    }

    @MainActor func monitor(_ model: Workspace) async throws {
        try checkWindow(model)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [store = model.plans] in try await store.monitorRevision(stamp.version) }
            group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
            group.addTask { [files = model.files] in try await stamp.monitorAccess(files) }
            group.addTask {
                try await LocalArchiveFile<MeetingNotePolicy>.monitor(home: book.home, allowMissing: false) {
                    try book.check()
                }
            }
            group.addTask {
                try await LocalArchiveFile<MeetingActionLedgerPolicy>.monitor(home: book.home, allowMissing: true) {
                    try index.ledger.check()
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    @MainActor func commit(_ action: Action, model: Workspace) async throws {
        try checkWindow(model)
        guard let row = rows.first(where: { $0.id == action.id }) else { throw MeetingActionLedgerPolicy.stale }
        try await MaterialReviewPage.background {
            try stamp.checkAccess(files)
            try book.check()
            try source.verifyDisk(home: book.home)
            try index.ledger.check()
            try verifyEvent()
        }
        try checkWindow(model)
        let lease = row.remote ? try OmniWriteCheckpoint(home: files.home).acquire() : nil
        defer { withExtendedLifetime(lease) {} }
        // The ledger holds the home directory lock for the final byte checks
        // and publication. No task/link write, retry or checkbox edit occurs.
        _ = try index.apply(action) {
            try checkWindow(model)
            guard try lease?.pending() == nil else { throw OmniWritePolicy.pending }
            try stamp.checkAccess(files)
            try checkPlan()
            try checkLinks()
            try book.check()
            try source.verifyDisk(home: files.home)
            try checkGrant()
        }
        MeetingPolicy.log.info("Committed one manually confirmed meeting action reference")
    }
}

extension MeetingReconciliation {
    static let partial = Problem("纪要已保存，关联位置尚未更新。请重新读取并核对原文。")

    func preview(_ id: UUID) throws -> MeetingCheckboxPatch {
        guard writable, let desired = states[id]?.desiredChecked,
              let binding = index.ledger[id], binding.key == source.key, binding.occurrence == meeting.id,
              let row = rows.first(where: { $0.id == id }), row.status == .bound,
              row.instance != nil, row.instance == binding.reviewIdentity,
              case .exact(let located) = row.location, located.anchor == binding.anchor
        else { throw MeetingActionLedgerPolicy.stale }
        try checkGrant()
        try book.check()
        try checkPlan()
        try checkLinks()
        try stamp.checkAccess(files)
        try source.verifyDisk(home: files.home)
        return try MeetingCheckboxPatch(body: source.body, binding: binding, ledger: index.ledger,
                                        desiredChecked: desired)
    }

    @MainActor func writeCheckbox(_ id: UUID, model: Workspace) async throws {
        try checkWindow(model)
        guard let binding = index.ledger[id] else { throw MeetingActionLedgerPolicy.stale }
        let patch = try await MaterialReviewPage.background {
            try verifyEvent()
            return try preview(id)
        }
        try checkWindow(model)
        let remote = rows.contains { $0.id == id && $0.remote }
        let checkpoint = OmniWriteCheckpoint(home: files.home)
        let lease = remote ? try checkpoint.acquire() : nil
        defer { withExtendedLifetime(lease) {} }
        guard try lease?.pending() == nil else { throw OmniWritePolicy.pending }
        let validate: @Sendable () throws -> Void = {
            try checkGrant()
            try stamp.checkAccess(files)
            try book.check()
            try checkPlan()
            try checkLinks()
            guard !remote || permit.current else { throw OmniSafety.stale }
        }
        try await model.saveVerifiedBody(patch.body, source: source) {
            try self.verifyEvent()
            try validate()
            try self.index.ledger.check()
        }
        // The library and private ledger are independent atomic files. A
        // post-save failure must never retry or invert a committed checkbox.
        do {
            guard let saved = model.materialEntry(source.key), saved.doc.body.utf8.elementsEqual(patch.body.utf8)
            else { throw Self.partial }
            let after = try SOPSource(saved)
            // Publication is complete. A dismissed sheet can no longer cancel
            // this bookkeeping, but all authorization and version checks stand.
            try await Task.detached(priority: .utility) {
                _ = try index.ledger.refreshAnchors(patch.anchors, key: source.key,
                    from: binding.anchor.bodyDigest) {
                    try validate()
                    try after.verifyDisk(home: files.home)
                    try validate()
                }
            }.value
            MeetingPolicy.log.info("Verified a meeting checkbox and refreshed the edition")
        } catch {
            MeetingPolicy.log.warning("Meeting note saved before action ledger could be advanced")
            throw Self.partial
        }
    }
}
