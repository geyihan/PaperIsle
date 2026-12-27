import Foundation
import IsleCore
import OSLog
import os

/// One read-only edition. A calendar request is never inferred from a date,
/// customer, saved note, or the system permission alone.
struct BriefingSession: Sendable {
    let id = UUID()
    let customer: OmniCustomerScope
    let label: String
    let projectIDs: Set<String>
    let lastSync: Date
    let briefing: CustomerBriefing
    var since: Date { briefing.since }
    var now: Date { briefing.now }
    var materials: BriefingMaterials? { evidence?.materials }
    var sources: MeetingBriefSourceIndex? { evidence?.sources }

    private let evidence: BriefingEvidence?
    private let stamp: MaterialReviewStamp
    private let home: URL
    private let zone: TimeZone
    private let rules: ActionRules
    private let permit: OmniAutomation.Permit
    private let linksDigest: Data
    private let checkGrant: @Sendable () throws -> Void
    private let verifyEvent: @Sendable () throws -> Void
    private let active = OSAllocatedUnfairLock(initialState: true)

    @MainActor static func checkAccess(_ model: Workspace) throws {
        let stamp = MaterialReviewStamp(model, customer: nil)
        try checkAccess(model, stamp: stamp)
    }

    /// Per-library authorization is intentionally independent of the large
    /// plan and task-link archives checked around the operation as a whole.
    private func checkAccess(_ files: WorkspaceFiles) throws {
        try Task.checkCancellation()
        try checkGrant()
        guard active.withLock({ $0 }), permit.current, home == files.home else { throw MaterialReviewPolicy.stale }
        try stamp.checkAccess(files)
    }

    @MainActor private static func checkAccess(_ model: Workspace, stamp: MaterialReviewStamp) throws {
        try Task.checkCancellation()
        guard stamp.enabled, model.omniRefresh.permit.current else { throw ExtensionPreferences.unavailable }
        guard stamp.ready, !model.taskTransfer.busy, model.taskLinks.issue == nil else { throw PlanArchivePolicy.stale }
        try stamp.checkAccess(model.files)
    }

    @MainActor static func load(_ model: Workspace, customer: OmniCustomerScope, since: Date,
                                includeMaterials: Bool = false, includeNotes: Bool = false,
                                meeting: Meeting? = nil, request: MeetingRequest? = nil,
                                now: Date = .now) async throws -> Self {
        switch (meeting, request) {
        case (nil, nil):
            return try await load(model, customer: customer, since: since, includeMaterials: includeMaterials,
                                  includeNotes: includeNotes, now: now, checkGrant: {}, verifyEvent: {})
        case let (meeting?, request?):
            _ = try request.validated([meeting])
            return try await load(model, customer: customer, since: since, includeMaterials: includeMaterials,
                                  includeNotes: includeNotes, now: now, occurrence: meeting.id,
                                  checkGrant: { try request.check() }, verifyEvent: {
                guard try request.read().contains(meeting) else { throw MeetingPolicy.unavailable }
            })
        default: throw MeetingPolicy.unavailable
        }
    }

    @MainActor static func load(_ model: Workspace, customer: OmniCustomerScope, since: Date,
                                includeMaterials: Bool = false, includeNotes: Bool = false,
                                now: Date = .now, occurrence: String? = nil,
                                checkGrant: @escaping @Sendable () throws -> Void,
                                verifyEvent: @escaping @Sendable () throws -> Void) async throws -> Self {
        try Task.checkCancellation()
        try customer.validate()
        try PlanPolicy.validateDate(since)
        try PlanPolicy.validateDate(now)
        guard since <= now, occurrence.map(LibraryFormat.validDigest) ?? true else { throw PlanPolicy.invalid }
        try checkGrant()
        let stamp = MaterialReviewStamp(model, customer: customer)
        try checkAccess(model, stamp: stamp)
        let store = model.plans, files = model.files, zone = TimeZone.current
        let permit = model.omniRefresh.permit, linksDigest = model.taskLinks.reportDigest
        guard let catalog = store.catalog, let synced = store.lastSync else { throw OmniFolderIndex.unavailable }
        let items = store.items, dependencies = store.dependencies, preferences = store.preferences
        let rules = model.planner.actions.values.rules
        try model.planner.actions.checkRevision()
        let checkPlans = store.reviewRevisionCheck(), checkLinks = model.taskLinks.reviewRevisionCheck()
        // Validate branch membership before accessing optional data. An invalid
        // project or tag must never silently fall back to a broader branch.
        let (scope, briefing) = try await MaterialReviewPage.background {
            try checkPlans()
            try checkLinks()
            let scope = try BriefingScope(customer: customer, catalog: catalog, items: items,
                                          preferences: preferences, now: now)
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, preferences: preferences,
                                              dependencies: dependencies, rules: rules, now: now, briefing: scope)
            let briefing = try CustomerBriefing(scope: scope, snapshot: snapshot, since: since)
            try checkGrant()
            try verifyEvent()
            return (scope, briefing)
        }
        try checkGrant()
        guard stamp == MaterialReviewStamp(model, customer: customer), permit.current,
              linksDigest == model.taskLinks.reportDigest else { throw MaterialReviewPolicy.stale }
        var evidence: BriefingEvidence?
        if includeMaterials || includeNotes {
            try checkAccess(model, stamp: stamp)
            evidence = try await BriefingEvidence.load(model, stamp: stamp, scope: scope, catalog: catalog,
                lastSync: synced, includeMaterials: includeMaterials, includeNotes: includeNotes,
                occurrence: occurrence, checkGrant: checkGrant)
        }
        try await MaterialReviewPage.background {
            try checkPlans()
            try checkLinks()
            try stamp.checkAccess(files)
            // A move or cancellation can leave calendar permissions intact.
            // Verify the occurrence again after the asynchronous source reads.
            try checkGrant()
            try verifyEvent()
        }
        let session = Self(customer: customer, label: scope.label, projectIDs: scope.projectIDs, lastSync: synced,
                           briefing: briefing, evidence: evidence, stamp: stamp, home: files.home, zone: zone,
                           rules: rules, permit: permit, linksDigest: linksDigest,
                           checkGrant: checkGrant, verifyEvent: verifyEvent)
        try session.checkWindow(model)
        try model.planner.actions.checkRevision()
        MeetingPolicy.log.info("Prepared read-only customer briefing")
        return session
    }

    @MainActor private func checkWindow(_ model: Workspace) throws {
        try Task.checkCancellation()
        try checkGrant()
        guard active.withLock({ $0 }), model.files.home == home, TimeZone.current == zone, stamp.ready, stamp.enabled,
              stamp == MaterialReviewStamp(model, customer: customer), !model.taskTransfer.busy,
              permit.current, permit.identity == model.omniRefresh.permit.identity,
              linksDigest == model.taskLinks.reportDigest, model.taskLinks.issue == nil,
              model.planner.actions.problem == nil, rules == model.planner.actions.values.rules
        else { throw MaterialReviewPolicy.stale }
        try evidence?.checkWindow(model)
    }

    @MainActor func current(_ model: Workspace) -> Bool {
        do { try checkWindow(model); return true }
        catch { return false }
    }

    @MainActor func check(_ model: Workspace) throws {
        try checkWindow(model)
        try stamp.checkAccess(model.files)
        try model.plans.checkRevision(stamp.version)
        try model.taskLinks.checkRevision()
        try model.planner.actions.checkRevision()
        try evidence?.check(home: home)
    }

    @MainActor func preview(_ key: EntryKey, in model: Workspace) async throws -> Entry {
        try checkWindow(model)
        guard let evidence, let expected = evidence.documents[key], let current = model.materialEntry(key),
              expected.matches(current) else { throw CitationPolicy.stale }
        let files = model.files
        let checkPlans = model.plans.reviewRevisionCheck(), checkLinks = model.taskLinks.reviewRevisionCheck()
        try await MaterialReviewPage.background {
            try checkAccess(files)
            try checkPlans()
            try checkLinks()
            try verifyEvent()
            try BriefingEvidence.verifyMaterials([key: expected]) { try checkAccess(files) }
            try evidence.check(home: home)
            try checkPlans()
            try checkLinks()
            try checkAccess(files)
            try verifyEvent()
        }
        try checkWindow(model)
        try checkAccess(files)
        try model.planner.actions.checkRevision()
        guard let latest = model.materialEntry(key), expected.matches(latest) else { throw CitationPolicy.stale }
        return latest
    }

    @MainActor func monitor(_ model: Workspace) async throws {
        // Copies held by a source preview must expire with the displayed page,
        // even when the workspace has not yet reloaded an external edit.
        defer {
            if !Task.isCancelled { active.withLock { $0 = false } }
        }
        try checkWindow(model)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [plans = model.plans] in try await plans.monitorRevision(stamp.version) }
            group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
            group.addTask { [files = model.files] in try await stamp.monitorAccess(files) }
            group.addTask { [actions = model.planner.actions] in
                try await LocalArchiveFile<ActionPreferences.Policy>.monitor(home: home, allowMissing: true) {
                    guard actions.values.rules == rules else { throw ActionPreferences.Policy.stale }
                    try actions.checkRevision()
                }
            }
            if let evidence {
                group.addTask { [files = model.files] in
                    try await evidence.monitor(home: home) { try checkAccess(files) }
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}
