import Foundation
import IsleCore
import OSLog
import os

/// Pin the delivery and its workspace together. A new permit or a refreshed
/// directory cannot authorize an edition built from an earlier snapshot.
struct ProjectDossierSessionGuard: Sendable {
    private let home: URL
    private let zone: String
    private let source: ReportSourceStamp
    private let stamp: MaterialReviewStamp
    private let work: PlanWorkScope
    private let permit: OmniAutomation.Permit
    private let active = OSAllocatedUnfairLock(initialState: true)
    private let checkPlanFiles: @Sendable () throws -> Void
    /// Per-library checks must never reread the entire plan and receipt log.
    let checkAccess: @Sendable () throws -> Void

    @MainActor init(_ model: Workspace, input: DeliveryInput) throws {
        try Task.checkCancellation()
        try input.context.validate()
        let store = model.plans
        let stamp = MaterialReviewStamp(model, customer: nil)
        let permit = model.omniRefresh.permit
        guard stamp.enabled, permit.current else { throw ExtensionPreferences.unavailable }
        try PlanPolicy.validateDate(input.opened)
        try PlanPolicy.validateDate(input.synced)
        guard input.context.kind == .project, input.context.filter.projectID != nil,
              input.version == stamp.version, input.synced == store.lastSync,
              store.catalog != nil else { throw PlanReport.Format.stale }
        home = model.files.home
        zone = input.context.zone
        source = input.source
        self.stamp = stamp
        work = store.preferences.workScope
        self.permit = permit
        let checkPlans = store.reviewRevisionCheck(), checkLinks = store.taskLinks.reviewRevisionCheck()
        checkPlanFiles = {
            try checkPlans()
            try Task.checkCancellation()
            try checkLinks()
        }
        checkAccess = { [files = model.files, active = self.active] in
            try Task.checkCancellation()
            guard active.withLock({ $0 }), permit.current else { throw ExtensionPreferences.unavailable }
            try stamp.checkAccess(files)
            try Task.checkCancellation()
            guard active.withLock({ $0 }), permit.current else { throw ExtensionPreferences.unavailable }
        }
        try check(model)
    }

    func invalidate() {
        active.withLock { $0 = false }
    }

    /// Revalidate the complete frozen plan once before reading a batch.
    /// The main-actor handoff checks both archives again before publication.
    func checkSources() throws {
        try checkAccess()
        try checkPlanFiles()
        try checkAccess()
    }

    /// Resolve the branch off the main actor before loading optional evidence.
    /// Keep labels for display only. Project IDs determine membership.
    func folderPath(for project: OmniCatalog.Project, in catalog: OmniCatalog,
                    filter: OmniTodayIndex.Filter) throws -> String? {
        guard project.id == filter.projectID else { throw OmniFolderIndex.unavailable }
        let scope = try work.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        guard scope.allowsProject(project.id) else { throw PlanWorkScope.outside }
        guard let parent = project.folderID else {
            guard filter.folderID == nil else { throw OmniFolderIndex.unavailable }
            return nil
        }
        let index = try OmniFolderIndex(catalog: catalog, work: scope)
        if let folder = filter.folderID {
            guard try index.projectIDs(in: folder)?.contains(project.id) == true else { throw OmniFolderIndex.unavailable }
        }
        guard let path = index.label(for: parent) else { throw OmniFolderIndex.unavailable }
        ReportPolicy.log.debug("Verified project dossier scope and source revisions")
        return path
    }

    /// Used during view updates. No archive reads or outline rebuilds here.
    @MainActor func checkWindow(_ model: Workspace) throws {
        try Task.checkCancellation()
        guard active.withLock({ $0 }), home == model.files.home, zone == TimeZone.current.identifier,
              stamp.ready, stamp.enabled, stamp == MaterialReviewStamp(model, customer: nil),
              permit.current, permit.identity == model.omniRefresh.permit.identity,
              work == model.plans.preferences.workScope, source.plan == model.plans.reportDigest,
              !model.taskTransfer.busy, model.taskLinks.issue == nil, source.links == model.taskLinks.reportDigest
        else { throw MaterialReviewPolicy.stale }
    }

    @MainActor func check(_ model: Workspace) throws {
        try checkWindow(model)
        try stamp.checkAccess(model.files)
        try source.check(store: model.plans, shelves: model.shelves)
    }

    @MainActor func monitor(_ model: Workspace) async throws {
        try checkWindow(model)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [store = model.plans] in try await store.monitorRevision(stamp.version) }
            group.addTask { [links = model.taskLinks] in try await links.monitorRevision() }
            group.addTask { [files = model.files] in try await stamp.monitorAccess(files) }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}
