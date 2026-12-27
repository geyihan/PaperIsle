import Darwin
import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("计划授权快照隔离存储")
struct MCPPlanStoreTests {
    private typealias Export = MCPAccess.PlanExport
    private typealias Registry = MCPAccess.Registry
    private typealias Client = MCPAccess.Client
    private typealias Rule = MCPAccess.PlanFile

    private enum Fixture {
        static let mode = 0o600, unsafe = 0o644, folder = 0o700
        static let name = "授权测试"
        static let source = Data("模拟计划内容，助手不解析".utf8)
        static let label = "合成标题"
        static let other = "隔离测试"
    }

    private func isolated(_ work: (Registry, Client, MCPAccess.Key, URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: Fixture.folder])
        defer { try? fs.removeItem(at: root) }
        let registry = Registry(home: root)
        let issued = try registry.issue(name: Fixture.name)
        let source = root.appending(path: Policy.PlanSource.file)
        let record = root.appending(path: Rule.name(issued.client.id))
        try Fixture.source.write(to: source)
        try permissions(source, Fixture.mode)
        try work(registry, issued.client, #require(MCPAccess.Key(issued.token)), source, record)
    }

    private func permissions(_ file: URL, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    private func content(rows: Int = 1, summary: Bool = true) throws -> Export {
        let id = UUID()
        let counts = summary ? Export.Summary(open: rows, completed: 0) : nil
        let project = Export.Project(id: id, title: Fixture.label, summary: counts)
        let tasks = (0..<rows).map { _ in Export.Row(id: UUID(), project: id, title: Fixture.label, completed: false) }
        return try Export(projects: [project], tasks: tasks)
    }

    @discardableResult
    private func publish(_ registry: Registry, _ client: Client) throws -> MCPAccess.PlanSnapshot {
        try registry.publishPlan(content(), capabilities: [.tasks, .review], for: client,
                                 replacing: registry.planSlot(for: client))
    }

    @Test func readRenewRevoke() throws {
        try isolated { registry, client, key, source, file in
            let old = try registry.planSlot(for: client)
            #expect(!old.hasRecord)
            #expect(old.hasSource)
            let empty = try registry.authorize(key)
            #expect(try empty.plan() == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let original = try registry.catalog()
            let first = try publish(registry, client)
            let issued = try registry.authorize(key)
            #expect(try issued.plan() == first)
            try issued.validateForDelivery()
            let data = try Data(contentsOf: file)
            #expect(data.range(of: Fixture.source) == nil)
            #expect(data.range(of: Data(client.digest.utf8)) == nil)
            #expect(data.range(of: Data(source.path.utf8)) == nil)
            let slot = try registry.planSlot(for: client)
            let next = try registry.publishPlan(first.content, capabilities: [.review, .tasks],
                                                for: client, replacing: slot)
            #expect(next.grant.generation != first.grant.generation)
            #expect(throws: Problem.self) { try issued.validateForDelivery() }
            #expect(throws: Problem.self) { try registry.revokePlan(for: client, replacing: slot) }
            #expect(throws: Problem.self) {
                try registry.publishPlan(first.content, capabilities: [.tasks, .review], for: client, replacing: slot)
            }
            #expect(try registry.currentPlan(for: client) == next)
            let current = try registry.authorize(key)
            #expect(try current.plan() == next)
            try registry.revokePlan(for: client, replacing: registry.planSlot(for: client))
            #expect(throws: Problem.self) { try current.validateForDelivery() }
            #expect(try registry.currentPlan(for: client) == nil)
            #expect(try Data(contentsOf: file).isEmpty)
            #expect(throws: Problem.self) {
                try registry.publishPlan(first.content, capabilities: [.tasks, .review], for: client, replacing: old)
            }
            try empty.validateForDelivery()
            #expect(try registry.catalog() == original)
            #expect(try Data(contentsOf: source) == Fixture.source)
        }
    }

    @Test func clientsAndCredentials() throws {
        try isolated { registry, client, key, _, file in
            let other = try registry.issue(name: Fixture.other).client
            let scope = try registry.planSlot(for: client)
            #expect(throws: Problem.self) {
                try registry.publishPlan(content(), capabilities: [.review, .tasks], for: other, replacing: scope)
            }
            let first = try publish(registry, client)
            let request = try registry.authorize(key)
            #expect(try request.plan() == first)
            #expect(try registry.currentPlan(for: other) == nil)
            let second = try publish(registry, other)
            let rotated = try registry.issue(name: client.name, replacing: client).client
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(try registry.currentPlan(for: rotated) == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            #expect(try registry.currentPlan(for: other) == second)
            try registry.revokePlan(for: rotated, replacing: registry.planSlot(for: rotated))
            #expect(try Data(contentsOf: file).isEmpty)
            try registry.remove(other)
            #expect(throws: Problem.self) { try registry.currentPlan(for: other) }
            let otherFile = registry.home.appending(path: Rule.name(other.id))
            #expect(!FileManager.default.fileExists(atPath: otherFile.path))
            try publish(registry, rotated)
            try registry.revokeAll()
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func sourceReplacementAndLoss() throws {
        try isolated { registry, client, key, source, _ in
            let initial = try publish(registry, client)
            let slot = try registry.planSlot(for: client)
            let request = try registry.authorize(key)
            #expect(try request.plan() == initial)
            try Fixture.source.write(to: source, options: .atomic)
            try permissions(source, Fixture.mode)
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            #expect(throws: Problem.self) {
                try registry.publishPlan(initial.content, capabilities: [.review, .tasks], for: client, replacing: slot)
            }
            try FileManager.default.removeItem(at: source)
            let missing = try registry.planSlot(for: client)
            #expect(!missing.hasSource)
            #expect(throws: Problem.self) { try publish(registry, client) }
            try registry.revokePlan(for: client, replacing: slot)
            #expect(try registry.currentPlan(for: client) == nil)
        }
    }

    @Test func corruptOrReplayedCopy() throws {
        try isolated { registry, client, key, _, file in
            let snapshot = try publish(registry, client)
            let request = try registry.authorize(key)
            #expect(try request.plan() == snapshot)
            var raw = try Data(contentsOf: file)
            try raw.write(to: file, options: .atomic)
            try permissions(file, Fixture.mode)
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            raw[raw.startIndex] ^= 1
            try raw.write(to: file)
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            let docs = try registry.authorize(key)
            #expect(try docs.readers().isEmpty)
            try docs.validateForDelivery()
            try registry.revokePlan(for: client, replacing: registry.planSlot(for: client))
            #expect(try registry.currentPlan(for: client) == nil)
        }
    }

    @Test func fileProtection() throws {
        try isolated { registry, client, _, source, file in
            let fs = FileManager.default
            try publish(registry, client)
            try permissions(file, Fixture.unsafe)
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            try permissions(file, Fixture.mode)
            let writer = try FileHandle(forWritingTo: file)
            try writer.truncate(atOffset: UInt64(Rule.maxBytes + 1))
            try writer.close()
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            try registry.revokePlan(for: client, replacing: registry.planSlot(for: client))
            try fs.removeItem(at: file)
            try fs.createSymbolicLink(at: file, withDestinationURL: source)
            #expect(throws: Problem.self) { try registry.planSlot(for: client) }
            #expect(throws: Problem.self) { try publish(registry, client) }
            try fs.removeItem(at: file)
            try fs.linkItem(at: source, to: file)
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            try fs.removeItem(at: file)
            try permissions(source, Fixture.unsafe)
            #expect(throws: Problem.self) { try publish(registry, client) }
            #expect(try Data(contentsOf: source) == Fixture.source)
        }
    }

    @Test func capabilitiesAndInputBounds() throws {
        try isolated { registry, client, _, _, _ in
            let initial = try registry.planSlot(for: client)
            let project = UUID()
            let row = Export.Row(id: UUID(), project: project, title: Fixture.label, completed: false)
            func group(_ count: Int, _ done: Int = 0) -> Export.Project {
                .init(id: project, title: Fixture.label, summary: .init(open: count, completed: done))
            }
            for name in ["", "  ", "标题\n注入", String(repeating: "a", count: Policy.PlanSource.maxTitle + 1)] {
                #expect(throws: Problem.self) {
                    try Export(projects: [.init(id: project, title: name, summary: nil)], tasks: [])
                }
            }
            #expect(throws: Problem.self) { try Export(projects: [group(Int.max, Int.max)], tasks: []) }
            #expect(throws: Problem.self) { try Export(projects: [group(-1)], tasks: []) }
            #expect(throws: Problem.self) { try Export(projects: [group(1), group(1)], tasks: []) }
            #expect(throws: Problem.self) { try Export(projects: [group(2)], tasks: [row, row]) }
            #expect(throws: Problem.self) {
                try Export(projects: [group(1)], tasks: [.init(id: UUID(), project: UUID(), title: Fixture.label,
                                                               completed: true)])
            }
            #expect(throws: Problem.self) {
                try registry.publishPlan(content(), capabilities: [.review], for: client, replacing: initial)
            }
            #expect(throws: Problem.self) {
                try registry.publishPlan(content(), capabilities: [.tasks], for: client, replacing: initial)
            }
            #expect(throws: Problem.self) {
                try registry.publishPlan(Export(projects: [group(0, 1)], tasks: [row]),
                                         capabilities: [.tasks, .review], for: client, replacing: initial)
            }
            let review = try Export(projects: [group(Policy.PlanSource.maxRemote)], tasks: [])
            let result = try registry.publishPlan(review, capabilities: [.review], for: client, replacing: initial)
            #expect(try registry.currentPlan(for: client) == result)
        }
    }

    @Test func lockedDirectory() throws {
        try isolated { registry, client, _, _, _ in
            let original = try publish(registry, client)
            let slot = try registry.planSlot(for: client)
            let fd = open(registry.home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            #expect(throws: Problem.self) { try registry.revokePlan(for: client, replacing: slot) }
            try #require(flock(fd, LOCK_UN) == 0)
            #expect(try registry.currentPlan(for: client) == original)
        }
    }

    @Test func documentGrantChanges() throws {
        try isolated { registry, client, key, source, file in
            let library = try LibraryStore.create(at: registry.home.appending(path: "示例库"), name: Fixture.name)
            try registry.allow(library, for: client, imagePreviews: false)
            let selected = try #require(try registry.catalog().clients.first)
            let first = try publish(registry, selected)
            let docs = try registry.authorize(key)
            let reader = try #require(try docs.readers().first)
            #expect(try reader.load().id == library.id)
            try registry.revokePlan(for: selected, replacing: registry.planSlot(for: selected))
            try docs.validateForDelivery()
            #expect(try reader.load().id == library.id)
            let second = try publish(registry, selected)
            #expect(first.grant.generation != second.grant.generation)
            let active = try registry.authorize(key)
            #expect(try active.plan() == second)
            try registry.revoke(id: library.id, for: selected)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(throws: Problem.self) { try active.validateForDelivery() }
            #expect(try registry.authorize(key).plan() == nil)
            #expect(try Data(contentsOf: source) == Fixture.source)
        }
    }

    @Test func invalidSessionAndUnknownFields() throws {
        try isolated { registry, client, key, _, file in
            let value = try publish(registry, client)
            let active = try registry.authorize(key)
            #expect(try active.plan() == value)
            let raw = try Data(contentsOf: file)
            let body = Data(raw.dropFirst(LibraryFormat.sha(Data()).utf8.count))
            var json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            json["uncheckedScope"] = true
            let changed = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
            let writer = try FileHandle(forWritingTo: file)
            let replacement = Data(LibraryFormat.sha(changed).utf8) + changed
            try writer.write(contentsOf: replacement)
            try writer.truncate(atOffset: UInt64(replacement.count))
            try writer.close()
            #expect(throws: Problem.self) { try registry.currentPlan(for: client) }
            #expect(throws: Problem.self) { try active.validateForDelivery() }
        }
    }

    @Test func largeSnapshot() throws {
        try isolated { registry, client, key, _, _ in
            let export = try content(rows: Policy.PlanSource.maxRemote)
            let initial = try registry.planSlot(for: client)
            let saved = try registry.publishPlan(export, capabilities: [.tasks, .review], for: client, replacing: initial)
            let request = try registry.authorize(key)
            #expect(try request.plan() == saved)
            try request.validateForDelivery()
        }
    }
}
