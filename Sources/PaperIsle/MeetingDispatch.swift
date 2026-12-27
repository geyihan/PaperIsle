import Foundation
import IsleCore
import OSLog

/// Remaining counts in the local archives. The inbox can be used before
/// the first sync, in which case there is no remote catalog to count.
struct MeetingCapacity {
    let local: Int
    let reserved: Int
    let document: Int
    let links: Int
    let remote: Int?
    let issue: Problem?

    @MainActor init(plans: PlanStore, key: EntryKey) {
        let records = plans.taskLinks.items
        let capacity = PlanCreationCapacity(plans: plans)
        reserved = capacity.reserved
        local = capacity.local
        remote = capacity.remote
        links = max(.zero, TaskLinkArchivePolicy.maxItems - records.count)
        document = max(.zero, TaskLinkPolicy.maxPerDocument - records.lazy.filter { $0.key == key }.count)
        if plans.issue != nil { issue = PlanArchivePolicy.unavailable }
        else if plans.taskLinks.issue != nil { issue = TaskLinkArchivePolicy.unavailable }
        else { issue = nil }
    }

    func problem(for destination: MeetingSubmission.Destination) -> Problem? {
        if let issue { return issue }
        guard local > .zero else { return PlanArchivePolicy.full }
        guard destination == .omniFocus else { return nil }
        guard document > .zero else { return TaskLinkArchivePolicy.documentFull }
        guard links > .zero else { return TaskLinkArchivePolicy.full }
        if let remote, remote <= .zero { return MeetingSubmissionUI.remoteFull }
        return nil
    }

    func check(_ destination: MeetingSubmission.Destination) throws {
        if let problem = problem(for: destination) { throw problem }
    }
}

/// A meeting authorizes a single dispatch. Keep its calendar, source and
/// archive checks local to the automation lane, outside the outgoing payload.
struct MeetingDispatch: Sendable {
    private let source: SOPSource
    private let book: MeetingBook
    private let access: SOPAccess
    private let links: TaskLinkStore
    private let checkPlan: @Sendable () throws -> Void
    private let verifyMeeting: @Sendable () throws -> Void
    private let checkLive: @MainActor @Sendable () throws -> Void
    let checkLease: OmniAutomation.Permit.WriteCheck

    /// A separate outbox records ambiguous results. Share the host lease
    /// with ordinary writes and reads without replacing their checkpoint.
    static func acquire(home: URL) throws -> OmniWriteCheckpoint.Lease {
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        guard try lease.pending() == nil else {
            MeetingPolicy.log.warning("Meeting operation blocked pending OmniFocus verification")
            throw OmniWritePolicy.pending
        }
        return lease
    }

    @MainActor init(source: SOPSource, meeting: Meeting, book: MeetingBook,
                    model: Workspace, version: UUID, permit: OmniAutomation.Permit,
                    lease: OmniWriteCheckpoint.Lease,
                    checkGrant: @escaping @MainActor @Sendable () throws -> Void,
                    verify: @escaping @Sendable () throws -> Void) throws {
        guard book.home == model.files.home, let note = book[meeting],
              note.key == source.key, note.draft == nil else { throw MeetingActionPolicy.changed }
        self.source = source
        self.book = book
        access = SOPAccess(model, customer: nil)
        links = model.taskLinks
        checkLease = lease.checkBeforeDispatch(nil)
        checkPlan = model.plans.reviewRevisionCheck()
        verifyMeeting = verify
        checkLive = {
            try checkGrant()
            guard permit.current, permit.identity == model.omniRefresh.permit.identity,
                  model.companionEnabled, !model.omniRefresh.requiresRefresh,
                  model.omniRefresh.reading == nil, !model.omniWrites.busy, !model.inProgress,
                  model.plans.generation == version, model.plans.issue == nil,
                  model.markdownNotices[source.key.library] == nil else { throw MeetingActionPolicy.changed }
            try source.check(model)
        }
        try checkLive()
    }

    /// Called with the archive directory locked. A competing local creation
    /// invalidates the plan used to check duplicates and remaining capacity.
    @MainActor func checkBeforeReservation(in store: TaskLinkStore) throws {
        guard store === links else { throw TaskLinkArchivePolicy.stale }
        try checkLive()
        try access.check()
        try book.check()
        try checkPlan()
    }

    func checkOnQueue() throws {
        do {
            try access.check()
            // The lane holds no archive directory lock here. Check the live editor too:
            // keystrokes may still be waiting for the draft debounce.
            try checkOnMain()
            // The event can move while the lane waits for a busy window.
            try verifyMeeting()
            // A different process may have published a new edition or changed
            // the work scope while the main actor was unavailable.
            try access.check()
            try book.check()
            try source.verifyDisk(home: book.home)
            try checkPlan()
            try access.check()
            try checkLease()
            // Disk and calendar reads may themselves outlive an authorization
            // change or a new unsaved edit.
            try checkOnMain()
            MeetingPolicy.log.debug("Meeting dispatch sources and permissions verified")
        } catch {
            MeetingPolicy.log.warning("Meeting dispatch withdrawn before transport")
            throw error
        }
    }

    private func checkOnMain() throws {
        try DispatchQueue.main.sync {
            try MainActor.assumeIsolated { try checkLive() }
        }
    }
}
