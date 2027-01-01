import Foundation
import IsleCore
import IsleStorage

/// Opens independently of the host extension. Revoking an unreadable or
/// outdated snapshot must not depend on being able to generate its replacement.
struct MCPPlanAuthorization: Sendable {
    typealias Capability = MCPAccess.PlanGrant.Capability

    static let stale = Problem("计划、客户端或授权已变更，请返回后重新打开。")
    static let unavailable = Problem("请启用 OmniFocus 扩展并完成一次同步，再选择计划项目。")
    static let invalid = Problem("项目或授权选项无效，请重新选择。")

    let client: MCPAccess.Client
    let slot: MCPAccess.PlanSlot
    let active: MCPAccess.PlanGrant?
    let activeProjects: [MCPAccess.PlanExport.Project]
    private let registry: MCPAccess.Registry

    static func load(client: MCPAccess.Client, registry: MCPAccess.Registry, home: URL) throws -> Self {
        try registry.checkPlanHome(home)
        let slot = try registry.planSlot(for: client)
        let snapshot = slot.hasRecord ? try? registry.currentPlan(for: client) : nil
        guard try registry.planSlot(for: client) == slot else { throw stale }
        return Self(client: client, slot: slot, active: snapshot?.grant,
                    activeProjects: snapshot?.content.projects ?? [], registry: registry)
    }

    func revoke() throws {
        guard slot.hasRecord else { throw Self.stale }
        try registry.revokePlan(for: client, replacing: slot)
    }

    // Preview is read-only. A peer can leave a marker without changing
    // the plan file or notifying the refresh controller in this window.
    private static func checkSource(_ home: URL, permit: OmniAutomation.Permit) throws {
        try permit.checkSettings()
        guard try OmniWriteCheckpoint(home: home).pending() == nil else { throw OmniWritePolicy.pending }
    }

    func pending(home: URL) throws -> [MCPAccess.PlanProposal] {
        try registry.checkPlanHome(home)
        guard active?.capabilities.contains(.proposals) == true else { throw Self.stale }
        return try registry.pendingProposals(for: client, at: slot)
    }

    enum Decision: Sendable {
        case approve(String)
        case reject
    }

    func citations(for proposal: MCPAccess.PlanProposal) throws -> [MCPAccess.ProposalCitation] {
        try registry.planCitations(for: client, proposal: proposal, at: slot)
    }

    func decide(_ proposal: MCPAccess.PlanProposal, action: Decision, home: URL,
                approving citations: [MCPAccess.ProposalCitation]? = nil) throws {
        try registry.checkPlanHome(home)
        guard let active, active.capabilities.contains(.proposals),
              active.generation == proposal.revision, active.projects.contains(proposal.project) else {
            throw Self.stale
        }
        let approved: [MCPAccess.ProposalCitation]?
        if case .approve = action {
            _ = try proposal.schedule?.resolved()
            approved = citations ?? []
        } else { approved = nil }
        try registry.consumeProposal(proposal, for: client, at: slot, approving: approved) { directory in
            if case .approve(let title) = action {
                guard let project = activeProjects.first(where: { $0.id == proposal.project }) else { throw Self.stale }
                try MCPProposalDrafts.insertLocked(proposal, client: client.id, title: title,
                                                   home: home, lockedDirectory: directory,
                                                   projectTitle: project.title, citations: approved ?? [])
            }
        }
    }

    struct Choices: Sendable, Equatable {
        var projects = [String]()
        var rights = Set<Capability>()

        var ready: Bool {
            Capability.valid(rights) && !projects.isEmpty && projects.count <= MCPAccess.PlanGrant.maxProjects &&
            Set(projects).count == projects.count && projects.allSatisfy(TaskLinkPolicy.validID)
        }

        mutating func set(_ right: Capability, enabled: Bool) {
            if enabled {
                guard right != .schedule || rights.contains(.tasks) else { return }
                rights.insert(right)
            } else {
                rights.remove(right)
                if right == .tasks { rights.remove(.schedule) }
            }
        }
    }

    struct Scope: Sendable {
        let authorization: MCPPlanAuthorization
        let customer: OmniSavedCustomer?
        let version: UUID
        let permit: OmniAutomation.Permit
        let home: URL
        let projection: MCPPlanProjection

        @MainActor func check(_ model: Workspace) throws {
            try MCPPlanAuthorization.check(model, permit: permit)
            guard version == model.plans.generation, home == model.files.home else { throw stale }
        }

        func preview(_ choices: Choices) throws -> Preview {
            guard choices.ready, permit.current else { throw invalid }
            try MCPPlanAuthorization.checkSource(home, permit: permit)
            let rights = Capability.allCases.filter(choices.rights.contains)
            let export = try projection.export(projects: choices.projects, capabilities: rights)
            let registry = authorization.registry
            guard try registry.planSlot(for: authorization.client) == authorization.slot,
                  permit.current else { throw stale }
            try MCPPlanAuthorization.checkSource(home, permit: permit)
            return Preview(scope: self, rights: rights, export: export)
        }
    }

    struct Preview: Sendable {
        let scope: Scope
        let rights: [Capability]
        let export: MCPAccess.PlanExport

        @MainActor func confirm(in model: Workspace) async throws {
            try Task.checkCancellation()
            try scope.check(model)
            // Publish only the reviewed value. Recomputing after confirmation
            // could include new tasks or a different customer selection.
            let access = scope.authorization
            let job = Task.detached(priority: .userInitiated) {
                try access.registry.checkPlanHome(scope.home)
                // Match the writer's lock order. The commit callback only
                // verifies this existing lease while the registry is locked.
                let sync = try OmniWriteCheckpoint(home: scope.home).acquire()
                defer { withExtendedLifetime(sync) {} }
                let checkSync = sync.checkBeforeDispatch(nil)
                try checkSync()
                // Keep extension consent stable through the registry's atomic
                // publication. Revocation of an existing grant never takes this lease.
                let lease = try SettingsWriteLease.acquire(home: scope.home)
                defer { withExtendedLifetime(lease) {} }
                try scope.permit.checkSettings()
                try access.registry.publishPlan(export, capabilities: rights, for: access.client,
                                                 replacing: access.slot) {
                    try scope.permit.checkSettings()
                    try SettingsWriteLease.check(lease, home: scope.home)
                    try checkSync()
                    guard scope.permit.current else { throw stale }
                }
            }
            _ = try await withTaskCancellationHandler(operation: { try await job.value },
                                                      onCancel: { job.cancel() })
        }
    }

    @MainActor private static func check(_ model: Workspace, permit: OmniAutomation.Permit) throws {
        guard model.companionEnabled, permit.current, model.plans.issue == nil else { throw unavailable }
        try checkSource(model.files.home, permit: permit)
        guard !model.inProgress, !model.omniWrites.busy, model.omniRefresh.reading == nil,
              !model.omniRefresh.requiresRefresh else { throw OmniWritePolicy.pending }
    }

    @MainActor func prepare(in model: Workspace, customerID: UUID?) async throws -> Scope {
        let permit = model.omniRefresh.permit
        try Self.check(model, permit: permit)
        guard slot.hasSource else { throw Self.unavailable }
        let store = model.plans
        let home = model.files.home, version = store.generation
        try registry.checkPlanHome(home)
        let customer: OmniSavedCustomer?
        if let customerID {
            guard let selection = store.preferences.savedCustomers?.first(where: { $0.id == customerID })
            else { throw OmniFolderIndex.unavailable }
            customer = selection
        } else {
            customer = nil
        }
        let digest = store.reportDigest, work = store.preferences.workScope
        let items = store.items, catalog = store.catalog
        let job = Task.detached(priority: .userInitiated) {
            // The helper only checks source metadata. Here the app additionally
            // matches the persisted bytes against its validated in-memory plan.
            let disk = try LocalArchiveFile<PlanArchivePolicy>(home: home).read()
            guard let disk, ReportSourceStamp.digest(disk) == digest else { throw Self.stale }
            let projection = try MCPPlanProjection(items: items, catalog: catalog, work: work,
                                                   customer: customer?.scope, enabled: permit.current)
            guard try registry.planSlot(for: client) == slot else { throw Self.stale }
            return Scope(authorization: self, customer: customer, version: version, permit: permit,
                         home: home, projection: projection)
        }
        let scope = try await withTaskCancellationHandler(operation: { try await job.value },
                                                         onCancel: { job.cancel() })
        try Task.checkCancellation()
        try scope.check(model)
        return scope
    }
}
