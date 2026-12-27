import Foundation
import IsleCore
import OSLog
import os

/// Native creation has not been verified on a real host. Release builds
/// contain only the explanation. There is no live transport or runtime switch.
enum ProjectAutomation {
    static let unavailable = "原生新建项目尚未通过 OmniFocus 实机验证，当前仅支持选择已有项目。"
}

#if DEBUG
extension ProjectAutomation {
    struct Simulation: Sendable {
        let read: OmniPlanReader.Transport
        let create: @Sendable (_ expression: String, _ input: Data) throws -> Data
    }

    struct Proposal: Sendable {
        fileprivate let version: UUID
        fileprivate let permit: OmniAutomation.Permit
        fileprivate let access: SOPAccess
        fileprivate let request: Request
        fileprivate let baseline: OmniCatalog
        fileprivate let customer: OmniCustomerScope?
        fileprivate let home: URL
    }

    fileprivate struct Request: Encodable, Sendable {
        let name: String
        let folders: [OmniCatalog.Folder]
        let projectCount: Int
        let folderCount: Int
    }

    // A generic manual sync may acknowledge a transport failure. It does
    // not prove that a project wasn't created. Keep a second opaque marker.
    private enum Marker: LocalArchivePolicy {
        static let file = "project-creation.state"
        static let ready = OmniWriteCheckpoint.Policy.ready
        static let maxBytes = OmniWriteCheckpoint.Policy.maxBytes
        static let unavailable = Problem("项目创建结果尚未核实，请保留现有记录，不要重复提交。")
        static let stale = OmniSafety.stale

        static func baseline(_ home: URL) throws -> Data? {
            let bytes = try LocalArchiveFile<Self>(home: home).read()
            guard bytes == nil || bytes == ready else { throw unavailable }
            return bytes
        }
    }

    /// The caller supplies the complete chain, destination first. Never
    /// resolve a name into a destination or fall back to the database root.
    @MainActor static func prepare(name: String, folderIDs: [String], customer: OmniCustomerScope?,
                                   model: Workspace) throws -> Proposal {
        try Task.checkCancellation()
        try PlanPolicy.check(name, PlanGroup.project.label, limit: PlanPolicy.maxFacet)
        guard !folderIDs.isEmpty, folderIDs.count < PlanPolicy.maxDepth,
              folderIDs.allSatisfy(SOPRun.validID), Set(folderIDs).count == folderIDs.count,
              customer?.tagID == nil, customer?.projectID == nil else { throw OmniSafety.stale }
        let permit = model.omniRefresh.permit, store = model.plans, home = model.files.home
        let access = SOPAccess(model, customer: customer)
        try SOPPreview.checkAccess(model, permit: permit)
        try access.check()
        try store.checkRevision(store.generation)
        try model.taskLinks.checkRevision()
        _ = try Marker.baseline(home)
        guard try SOPJournal(home: home).read().run == nil,
              let catalog = store.catalog, catalog.supportsWriting,
              catalog.projects.count < OmniCatalog.maxProjects else { throw OmniSafety.stale }
        try catalog.validate(items: store.items)
        let work = store.preferences.workScope
        let scope = try work.resolve(catalog: catalog)
        guard !scope.unavailable, let destination = folderIDs.first, scope.allowsFolder(destination),
              work.excludedFolders.isDisjoint(with: folderIDs),
              work.includedFolders.isEmpty || !work.includedFolders.isDisjoint(with: folderIDs)
        else { throw PlanWorkScope.outside }
        if let customer {
            try customer.validate()
            guard folderIDs.contains(customer.folderID), scope.allowsFolder(customer.folderID) else {
                throw OmniFolderIndex.unavailable
            }
        }
        let directory = Dictionary(uniqueKeysWithValues: catalog.folders.map { ($0.id, $0) })
        let folders = folderIDs.compactMap { directory[$0] }
        guard folders.count == folderIDs.count,
              folders.map(\.parentID) == folderIDs.dropFirst().map(Optional.some) + [nil],
              !catalog.projects.contains(where: {
                  $0.folderID == destination && Organization.key($0.name) == Organization.key(name)
              }) else { throw OmniSafety.stale }
        let request = Request(name: name, folders: folders, projectCount: catalog.projects.count,
                              folderCount: catalog.folders.count)
        return Proposal(version: store.generation, permit: permit, access: access, request: request,
                        baseline: catalog, customer: customer, home: home)
    }

    @MainActor static func confirm(_ proposal: Proposal, in model: Workspace,
                                   simulated: Simulation) async throws -> PlanFacet {
        let store = model.plans, sync = model.omniRefresh, request = proposal.request
        guard proposal.home == model.files.home, proposal.version == store.generation,
              proposal.permit.identity == sync.permit.identity else { throw OmniSafety.stale }
        try proposal.access.check()
        let fresh = try prepare(name: request.name, folderIDs: request.folders.map(\.id),
                                customer: proposal.customer, model: model)
        guard fresh.baseline == proposal.baseline else { throw OmniSafety.stale }
        let input = try OmniAutomation.Clock.encode(request)
        let checkPlan = store.reviewRevisionCheck(), checkLinks = model.taskLinks.reviewRevisionCheck()
        let reader = OmniPlanReader(transport: simulated.read)
        let token = Data(UUID().uuidString.utf8)
        let dispatched = OSAllocatedUnfairLock(initialState: false)
        try sync.beginWrite(.editor)
        defer { sync.endWrite() }
        do {
            let facet = try await OmniAutomation.checkingBeforeDispatch({
                try proposal.access.check()
                try checkPlan()
                try checkLinks()
            }) {
                let preflight = try await proposal.permit.scoped { try await reader.readSnapshot() }
                try Task.checkCancellation()
                guard preflight.catalog == proposal.baseline else { throw OmniSafety.stale }
                let receipt = try await proposal.permit.scoped {
                    try await OmniAutomation.perform {
                        let baseline = try Marker.baseline(proposal.home)
                        try LocalArchiveFile<Marker>(home: proposal.home).publish(token, replacing: baseline)
                        dispatched.withLock { $0 = true }
                        return try simulated.create(expression, input)
                    }
                }
                try Task.checkCancellation()
                try proposal.access.check()
                try store.checkRevision(proposal.version)
                guard proposal.permit.current, receipt.count <= OmniFocusScript.outputLimit,
                      let reply = try JSONSerialization.jsonObject(with: receipt) as? [String: String],
                      reply.count == 1, let id = reply["id"], SOPRun.validID(id),
                      !proposal.baseline.projects.contains(where: { $0.id == id })
                else { throw Marker.unavailable }
                let result = PlanFacet(id: id, path: request.folders.reversed().map(\.name) + [request.name])
                _ = try await OmniPlanSync.run(.manual, store: store, preferences: { model.extensions },
                    reader: reader, verifyingWrite: true, permit: proposal.permit, validateReadback: { after in
                        try proposal.access.check()
                        try checkLinks()
                        let directory = after.catalog, before = preflight.catalog
                        guard after.items == preflight.items, directory.folders == before.folders,
                              directory.tags == before.tags, directory.parents == before.parents,
                              directory.completionStates == before.completionStates,
                              directory.taskMeta == before.taskMeta, directory.displayOnly == before.displayOnly,
                              directory.capabilities == before.capabilities, directory.tagMeta == before.tagMeta,
                              directory.mutuallyExclusiveTagIDs == before.mutuallyExclusiveTagIDs,
                              directory.droppedTagIDs == before.droppedTagIDs, directory.perspectives == before.perspectives,
                              directory.projects.filter({ $0.id != id }) == before.projects,
                              let created = directory.projects.first(where: { $0.id == id }),
                              created.status == .active, created.repeating == false,
                              created.folderID == request.folders.first?.id,
                              created.name.utf8.elementsEqual(request.name.utf8),
                              try directory.projectFacets().contains(result),
                              try store.preferences.workScope.resolve(catalog: directory).allowsProject(id)
                        else { throw Marker.unavailable }
                    }, links: model.verifiedOmniLinks)
                return result
            }
            try LocalArchiveFile<Marker>(home: proposal.home).publish(Marker.ready, replacing: token)
            sync.wroteVerified()
            PlanArchivePolicy.log.info("Simulated project creation verified")
            return facet
        } catch {
            guard dispatched.withLock({ $0 }) else {
                throw OmniSafety.stale
            }
            sync.wroteTask(.needsRefresh(Marker.unavailable.message))
            PlanArchivePolicy.log.warning("Simulated project result pending verification")
            throw Marker.unavailable
        }
    }
}
#endif
