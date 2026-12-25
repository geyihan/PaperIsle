import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("本机 MCP 脱敏访问记录")
struct MCPAuditTests {
    private typealias Rule = MCPAudit.Rule
    private typealias Store = MCPAudit.Store
    private enum Fixture {
        static let tool = "get_topic"
        static let unsafeTool = "无效工具 /private/example?token=example"
        static let privateDirectory = 0o700, privateFile = 0o600, sharedFile = 0o644
        static let writers = 8
    }

    private func isolated(_ body: (Store, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Fixture.privateDirectory])
        defer { try? fs.removeItem(at: home) }
        try body(Store(home: home), home.appending(path: Rule.directory).appending(path: Rule.file))
    }

    @Test("仅保存固定工具、客户端标识与结果，最新在前")
    func privacy() throws {
        try isolated { store, file in
            let fs = FileManager.default
            #expect(try store.recent().isEmpty)
            #expect(!fs.fileExists(atPath: file.deletingLastPathComponent().path))
            let id = UUID()
            try store.record(clientID: id, tool: Fixture.tool, outcome: .allowed)
            try store.record(clientID: nil, tool: Fixture.unsafeTool, outcome: .denied)
            let events = try Store(home: store.home).recent()
            #expect(events.map(\.tool) == [Rule.unknown, Fixture.tool])
            #expect(events.map(\.outcome) == [.denied, .allowed])
            #expect(events.first?.clientID == nil)
            #expect(events.last?.clientID == id)
            let raw = try Data(contentsOf: file)
            #expect(!String(decoding: raw, as: UTF8.self).contains(Fixture.unsafeTool))
            let objects = try #require(try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
            let fields = Set(objects.flatMap { $0.keys })
            #expect(fields == ["id", "date", "clientID", "tool", "outcome"])
            let directory = file.deletingLastPathComponent()
            let dirMode = try fs.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
            let fileMode = try fs.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(dirMode == Fixture.privateDirectory)
            #expect(fileMode == Fixture.privateFile)
            #expect(throws: Problem.self) { try store.record(clientID: nil, tool: Fixture.tool, outcome: .allowed) }
            #expect(throws: Problem.self) { try store.record(clientID: id, tool: Fixture.unsafeTool, outcome: .allowed) }
            #expect(try store.recent() == events)
        }
    }

    @Test("只淘汰最旧的记录，超限、损坏或含额外字段的文件不覆盖")
    func retentionAndValidation() throws {
        try isolated { store, file in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let id = UUID()
            try store.record(clientID: id, tool: Fixture.tool, outcome: .failed)
            let seed = (0...Rule.maxEvents).map { _ in
                MCPAudit.Event(id: UUID(), date: Date(), clientID: id, tool: Fixture.tool, outcome: .failed)
            }
            try encoder.encode(Array(seed.prefix(Rule.maxEvents))).write(to: file)
            try store.record(clientID: id, tool: Fixture.tool, outcome: .cancelled)
            let latest = try store.recent()
            #expect(latest.count == Rule.maxEvents)
            #expect(latest.first?.outcome == .cancelled)
            #expect(latest.dropFirst().elementsEqual(seed.prefix(Rule.maxEvents - 1)))
            let extra = String(decoding: try encoder.encode([seed[0]]), as: UTF8.self)
                .replacingOccurrences(of: "{", with: "{\"extra\":true,")
            let invalid = [Data(extra.utf8), try encoder.encode(seed), try encoder.encode([seed[0], seed[0]]),
                           Data(repeating: .zero, count: Rule.maxBytes + 1), Data()]
            for bytes in invalid {
                try bytes.write(to: file)
                #expect(throws: Problem.self) { try store.recent() }
                #expect(throws: Problem.self) { try store.record(clientID: id, tool: Fixture.tool, outcome: .allowed) }
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }

    @Test("拒绝缺失的应用目录、不安全权限和文件或父目录链接")
    func protectedStorage() throws {
        try isolated { store, file in
            let fs = FileManager.default
            let sibling = store.home.appending(path: UUID().uuidString)
            let missing = Store(home: sibling)
            #expect(try missing.recent().isEmpty)
            #expect(throws: Problem.self) { try missing.record(clientID: nil, tool: Fixture.tool, outcome: .denied) }
            #expect(!fs.fileExists(atPath: sibling.path))
            try store.record(clientID: nil, tool: Fixture.tool, outcome: .denied)
            let original = try Data(contentsOf: file)
            func reject() {
                #expect(throws: Problem.self) { try store.recent() }
                #expect(throws: Problem.self) { try store.record(clientID: nil, tool: Fixture.tool, outcome: .denied) }
            }
            try fs.setAttributes([.posixPermissions: Fixture.sharedFile], ofItemAtPath: file.path)
            reject()
            try fs.setAttributes([.posixPermissions: Fixture.privateFile], ofItemAtPath: file.path)
            try fs.linkItem(at: file, to: sibling)
            reject()
            try fs.removeItem(at: file)
            try fs.createSymbolicLink(at: file, withDestinationURL: sibling)
            reject()
            #expect(try Data(contentsOf: sibling) == original)
            try fs.removeItem(at: file.deletingLastPathComponent())
            try fs.createSymbolicLink(at: file.deletingLastPathComponent(), withDestinationURL: store.home)
            reject()
            #expect(!fs.fileExists(atPath: store.home.appending(path: Rule.file).path))
        }
    }

    @Test("并发追加不能互相覆盖")
    func concurrentWriters() async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: Fixture.privateDirectory])
        defer { try? fs.removeItem(at: home) }
        let clients = (0..<Fixture.writers).map { _ in UUID() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask {
                    try Store(home: home).record(clientID: client, tool: Fixture.tool, outcome: .allowed)
                }
            }
            try await group.waitForAll()
        }
        let events = try Store(home: home).recent()
        #expect(events.count == clients.count)
        #expect(Set(events.compactMap(\.clientID)) == Set(clients))
    }
}
