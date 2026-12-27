import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("MCP 计划授权换代和提交中断")
struct MCPPlanSynchronizationTests {
    private typealias Registry = MCPAccess.Registry
    private typealias Export = MCPAccess.PlanExport
    private enum Fixture {
        static let folder = 0o700, file = 0o600
        static let source = Data("测试计划".utf8)
        static let client = "合成客户端"
        static let project = "合成项目"
        static let title = "合成提案"
        static let rights: [MCPAccess.PlanGrant.Capability] = [.tasks, .proposals]
    }

    private func isolated(_ work: (Registry, MCPAccess.Client, MCPAccess.Key, MCPAccess.PlanSnapshot) async throws -> Void)
        async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: Fixture.folder])
        defer { try? files.removeItem(at: home) }
        let source = home.appending(path: Policy.PlanSource.file)
        try Fixture.source.write(to: source)
        try files.setAttributes([.posixPermissions: Fixture.file], ofItemAtPath: source.path)
        let registry = Registry(home: home)
        let issued = try registry.issue(name: Fixture.client)
        let project = Export.Project(id: UUID(), title: Fixture.project, summary: nil)
        let row = Export.Row(id: UUID(), project: project.id, title: Fixture.title, completed: false)
        let snapshot = try registry.publishPlan(Export(projects: [project], tasks: [row]), capabilities: Fixture.rights,
                                                for: issued.client, replacing: registry.planSlot(for: issued.client))
        try await work(registry, issued.client, #require(MCPAccess.Key(issued.token)), snapshot)
        #expect(try Data(contentsOf: source) == Fixture.source)
    }

    @Test func queuedReadCannotAdoptRegrant() async throws {
        try await isolated { registry, client, key, snapshot in
            let revoked = try registry.authorize(key)
            let queued = try registry.authorize(key)
            let writing = try registry.authorize(key)
            for request in [revoked, queued, writing] { try request.pinPlan() }
            let peer = Registry(home: registry.home)
            try peer.revokePlan(for: client, replacing: peer.planSlot(for: client))
            #expect(throws: Problem.self) { try revoked.plan() }
            let fresh = try peer.publishPlan(snapshot.content, capabilities: Fixture.rights,
                                             for: client, replacing: peer.planSlot(for: client))
            #expect(fresh.grant.generation != snapshot.grant.generation)
            #expect(throws: Problem.self) { try queued.plan() }
            #expect(throws: Problem.self) { try queued.pinPlan() }
            #expect(throws: Problem.self) { try queued.validateForDelivery() }
            let proposal = try MCPAccess.PlanProposal(id: UUID(), revision: fresh.grant.generation,
                                                       project: fresh.content.projects[0].id, title: Fixture.title)
            #expect(throws: Problem.self) { try writing.submitProposal(proposal) }
            let slot = try peer.planSlot(for: client)
            #expect(try peer.pendingProposals(for: client, at: slot).isEmpty)
            let current = try registry.authorize(key)
            try current.pinPlan()
            #expect(try current.plan() == fresh)
            try current.validateForDelivery()
        }
    }

    @Test func interruptedPublicationLeavesPreviousInbox() async throws {
        try await isolated { registry, client, key, snapshot in
            let proposal = try MCPAccess.PlanProposal(id: UUID(), revision: snapshot.grant.generation,
                                                       project: snapshot.content.projects[0].id, title: Fixture.title)
            try registry.authorize(key).submitProposal(proposal)
            let slot = try registry.planSlot(for: client)
            let files = FileManager.default
            let original = try files.contentsOfDirectory(atPath: registry.home.path).sorted()
            for rights in [Fixture.rights, [.tasks]] {
                let job = Task.detached {
                    try registry.publishPlan(snapshot.content, capabilities: rights, for: client, replacing: slot) {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                await #expect(throws: CancellationError.self) { try await job.value }
                #expect(try registry.planSlot(for: client) == slot)
                #expect(try registry.pendingProposals(for: client, at: slot) == [proposal])
                #expect(try files.contentsOfDirectory(atPath: registry.home.path).sorted() == original)
            }
        }
    }

    @Test func cancelledDuringProposalAuditCannotInsert() async throws {
        try await isolated { registry, client, key, snapshot in
            let proposal = try MCPAccess.PlanProposal(id: UUID(), revision: snapshot.grant.generation,
                                                       project: snapshot.content.projects[0].id, title: Fixture.title)
            let slot = try registry.planSlot(for: client)
            let job = Task.detached {
                try registry.enqueue(proposal, client: client, slot: slot, grant: snapshot.grant) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            await #expect(throws: CancellationError.self) { try await job.value }
            #expect(try registry.pendingProposals(for: client, at: slot).isEmpty)
            try registry.authorize(key).submitProposal(proposal)
            #expect(try registry.pendingProposals(for: client, at: slot) == [proposal])
        }
    }
}
