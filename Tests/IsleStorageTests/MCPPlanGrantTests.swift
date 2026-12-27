import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("计划独立授权契约")
struct MCPPlanGrantTests {
    private typealias Grant = MCPAccess.PlanGrant

    private func isolated(_ body: (MCPAccess.Registry, MCPAccess.Client) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: home) }
        let store = MCPAccess.Registry(home: home)
        let issued = try store.issue(name: "示例客户端")
        try body(store, issued.client)
    }

    @Test func scopeAndRenewal() throws {
        try isolated { store, client in
            let other = try store.issue(name: "另一个客户端").client
            let project = UUID()
            let initial = try store.catalog()
            let grant = try Grant(client: client, projects: [project], capabilities: [.review])
            let fresh = try Grant(client: client, projects: [project], capabilities: [.review])
            let bytes = try JSONEncoder().encode(grant)
            let value = try JSONDecoder().decode(Grant.self, from: bytes)
            #expect(value == grant)
            #expect(bytes.range(of: Data(client.digest.utf8)) == nil)
            #expect(bytes.range(of: Data(client.name.utf8)) == nil)
            try value.require(.review, client: client, generation: grant.generation, project: project)
            #expect(throws: Problem.self) {
                try fresh.require(.review, client: client, generation: grant.generation, project: project)
            }
            #expect(throws: Problem.self) {
                try value.require(.review, client: other, generation: grant.generation, project: project)
            }
            #expect(throws: Problem.self) {
                try value.require(.review, client: client, generation: grant.generation, project: UUID())
            }
            for right in [Grant.Capability.tasks, .proposals] {
                #expect(throws: Problem.self) {
                    try value.require(right, client: client, generation: grant.generation, project: project)
                }
            }
            #expect(try store.catalog() == initial)
            let rotated = try store.issue(name: client.name, replacing: client).client
            #expect(throws: Problem.self) {
                try value.require(.review, client: rotated, generation: grant.generation, project: project)
            }
        }
    }

    @Test func invalidScopes() throws {
        try isolated { _, client in
            let projects = (0..<Grant.maxProjects).map { _ in UUID() }
            let id = UUID()
            _ = try Grant(client: client, projects: projects, capabilities: Grant.Capability.allCases)
            for invalid in [[], [id, id], projects + [id]] {
                #expect(throws: Problem.self) {
                    try Grant(client: client, projects: invalid, capabilities: [.tasks])
                }
            }
            for invalid in [[], [Grant.Capability.tasks, .tasks]] {
                #expect(throws: Problem.self) {
                    try Grant(client: client, projects: projects, capabilities: invalid)
                }
            }
        }
    }

    @Test func rejectMalformedArchive() throws {
        try isolated { _, client in
            let project = UUID()
            let grant = try Grant(client: client, projects: [project], capabilities: [.tasks])
            let bytes = try JSONEncoder().encode(grant)
            let fields = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let id = project.uuidString
            let changes: [(String, Any?)] = [
                ("schema", 99), ("allowAll", true), ("generation", nil), ("clientID", "invalid"),
                ("clientRevision", NSNull()), ("projects", [id, id]), ("projects", []),
                ("projects", Array(repeating: id, count: Grant.maxProjects + 1)),
                ("capabilities", ["tasks", "tasks"]), ("capabilities", ["write"]), ("capabilities", [])
            ]
            for (key, replacement) in changes {
                var rejected = fields
                rejected[key] = replacement
                let data = try JSONSerialization.data(withJSONObject: rejected)
                #expect(throws: Problem.self) { try JSONDecoder().decode(Grant.self, from: data) }
            }
        }
    }
}
