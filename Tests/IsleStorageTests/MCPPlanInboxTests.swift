import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("提案请求与去重边界")
struct MCPPlanInboxTests {
    private typealias Inbox = MCPAccess.PlanInbox
    private typealias Proposal = MCPAccess.PlanProposal
    private typealias Grant = MCPAccess.PlanGrant

    private func setup(_ work: (MCPAccess.Client, Grant, UUID) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try MCPAccess.Registry(home: root).issue(name: "合成提案客户端").client
        let project = UUID()
        let grant = try Grant(client: client, projects: [project], capabilities: [.proposals])
        try work(client, grant, project)
    }

    @Test func exactReplaysStayConsumed() throws {
        try setup { _, grant, project in
            var queue = try Inbox(grant: grant)
            let item = try Proposal(id: UUID(), revision: grant.generation, project: project, title: "仅预览的任务")
            let changed = try Proposal(id: item.id, revision: item.revision, project: project, title: "替换文本")
            let inserted = try queue.submit(item, grant: grant)
            let repeated = try queue.submit(item, grant: grant)
            #expect(inserted && !repeated)
            #expect(throws: Problem.self) { try queue.submit(changed, grant: grant) }
            #expect(throws: Problem.self) { try queue.consume(changed, grant: grant) }
            try queue.consume(item, grant: grant)
            let bytes = try JSONEncoder().encode(queue)
            #expect(bytes.range(of: Data(item.title.utf8)) == nil)
            var restored = try JSONDecoder().decode(Inbox.self, from: bytes)
            let replay = try restored.submit(item, grant: grant)
            #expect(!replay && restored.entries.count == 1)
            #expect(restored.entries.first?.proposal == nil)
            #expect(throws: Problem.self) { try restored.consume(item, grant: grant) }
        }
    }

    @Test func scopeAndInput() throws {
        try setup { client, grant, project in
            let read = try Grant(client: client, projects: [project], capabilities: [.tasks, .review])
            #expect(throws: Problem.self) { try Inbox(grant: read) }
            let fresh = try Grant(client: client, projects: [project], capabilities: [.proposals])
            var queue = try Inbox(grant: grant)
            #expect(throws: Problem.self) { try queue.validate(grant: fresh) }
            for title in ["", "  ", " 行首", "行\n尾", "包含\u{0}空字符", String(repeating: "文", count: Proposal.titleLimit + 1)] {
                #expect(throws: Problem.self) {
                    try Proposal(id: UUID(), revision: grant.generation, project: project, title: title)
                }
            }
            for (revision, target) in [(grant.generation, UUID()), (fresh.generation, project)] {
                let item = try Proposal(id: UUID(), revision: revision, project: target, title: "合成提案")
                #expect(throws: Problem.self) { try queue.submit(item, grant: grant) }
            }
            #expect(queue.entries.isEmpty)
        }
    }

    @Test func invalidStoredData() throws {
        try setup { _, grant, project in
            var queue = try Inbox(grant: grant)
            let item = try Proposal(id: UUID(), revision: grant.generation, project: project, title: "示例")
            _ = try queue.submit(item, grant: grant)
            var fields = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(queue)) as? [String: Any])
            let records = try #require(fields["entries"] as? [[String: Any]])
            fields["entries"] = Array(repeating: records[0], count: Inbox.capacity + 1)
            let oversized = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: Problem.self) { try JSONDecoder().decode(Inbox.self, from: oversized) }
            var altered = records[0]
            altered["digest"] = LibraryFormat.sha(Data())
            fields["entries"] = [altered]
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            let modified = try JSONDecoder().decode(Inbox.self, from: bytes)
            #expect(throws: Problem.self) { try modified.validate(grant: grant) }
        }
    }

    @Test func boundedAndIdempotent() throws {
        try setup { _, grant, project in
            var queue = try Inbox(grant: grant)
            let items = try (0...Inbox.capacity).map { n in
                try Proposal(id: UUID(), revision: grant.generation, project: project, title: "测试 \(n)")
            }
            for item in items.prefix(Inbox.capacity) { _ = try queue.submit(item, grant: grant) }
            #expect(throws: Problem.self) { try queue.submit(items[Inbox.capacity], grant: grant) }
            let replay = try queue.submit(items[0], grant: grant)
            #expect(!replay && queue.entries.count == Inbox.capacity)
        }
    }
}
