import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划模板私有归档")
struct PlannerTemplateStoreTests {
    private struct Record: PlannerTemplateRecord {
        static let archiveFile = "example-templates.json"
        var id = UUID()
        let name: String
        var content = Sample.content

        func validate() throws {
            guard !content.isEmpty else { throw PlanPolicy.invalid }
        }
    }

    private typealias Store = PlannerTemplateStore<Record>
    private enum Sample {
        static let first = "Reading", second = "整理", content = "示例"
        static let names = ["", " ", "名称 ", "换\n行", "列\t名"]
        static let unit = "项"
        static let boundary = String(repeating: unit, count: Store.maxName)
        static let privateMode = 0o600, publicMode = 0o644
        static let schema = 1, futureSchema = 2
        static let corrupt = Data("{".utf8)
        static let moved = "renamed"
    }

    private struct Input: Encodable {
        var schema = Sample.schema
        let revision = UUID()
        var values: [Record]
    }

    private func isolated(_ run: (Store, URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try run(Store(home: home), home.appending(path: Record.archiveFile))
    }

    @Test("空读取不建文件，增删按顺序落盘，写入的文件仅属主可读写")
    func roundTrip() throws {
        try isolated { store, file in
            let start = try store.read()
            #expect(start.values.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let first = Record(name: Sample.first), second = Record(name: Sample.boundary)
            let added = try store.adding(first, to: start)
            let both = try store.adding(second, to: added)
            let disk = Store(home: store.home)
            #expect(try disk.read().values == [first, second])
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == Sample.privateMode)
            let remaining = try disk.removing(first.id, from: both)
            #expect(remaining.values == [second])
            _ = try disk.removing(second.id, from: remaining)
            #expect(try store.read().values.isEmpty)
        }
    }

    @Test("名称、标识、模板字段和实际编码字节均须有效，失败时保留原文件")
    func rejectInvalidRequests() throws {
        try isolated { store, file in
            let record = Record(name: Sample.first)
            let saved = try store.adding(record, to: store.read())
            let original = try Data(contentsOf: file)
            let names = Sample.names + [Sample.boundary + Sample.unit, Sample.first.lowercased()]
            let invalid = names.map { Record(name: $0) } + [
                Record(id: record.id, name: Sample.second),
                Record(name: Sample.second, content: ""),
                Record(name: Sample.second, content: String(repeating: Sample.unit, count: Store.maxBytes))
            ]
            for entry in invalid {
                #expect(throws: Problem.self) { try store.adding(entry, to: saved) }
            }
            #expect(throws: Problem.self) { try store.removing(UUID(), from: saved) }
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test("拒绝过期快照，包括其他窗口先保存和内容改回原值")
    func staleRevisions() throws {
        try isolated { store, file in
            let first = Record(name: Sample.first), second = Record(name: Sample.second)
            let other = Store(home: store.home)
            let empty = try other.read()
            let one = try store.adding(first, to: store.read())
            #expect(throws: Problem.self) { try other.adding(second, to: empty) }
            let both = try other.adding(second, to: other.read())
            _ = try other.removing(second.id, from: both)
            let current = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try store.removing(first.id, from: one) }
            #expect(try Data(contentsOf: file) == current)
            #expect(try store.read().values == one.values)
        }
    }

    @Test("空快照也不能跨目录使用，原路径换成新目录后拒绝写入")
    func directoryIsolation() throws {
        try isolated { store, file in
            let empty = try store.read()
            let entry = Record(name: Sample.first)
            try isolated { other, destination in
                #expect(throws: Problem.self) { try other.adding(entry, to: empty) }
                #expect(!FileManager.default.fileExists(atPath: destination.path))
            }
            let moved = store.home.deletingLastPathComponent().appending(path: UUID().uuidString + Sample.moved)
            try FileManager.default.moveItem(at: store.home, to: moved)
            defer { try? FileManager.default.removeItem(at: moved) }
            try FileManager.default.createDirectory(at: store.home, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try store.adding(entry, to: empty) }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test("拒绝过量记录、未知格式、重复内容及损坏数据，旧快照不能覆盖坏文件")
    func invalidArchives() throws {
        try isolated { store, file in
            let record = Record(name: Sample.first)
            let saved = try store.adding(record, to: store.read())
            let inputs = [
                Input(schema: Sample.futureSchema, values: []),
                Input(values: [record, Record(name: Sample.first.lowercased())]),
                Input(values: [record, Record(id: record.id, name: Sample.second)]),
                Input(values: [Record(name: Sample.first, content: "")]),
                Input(values: (0...Store.maxCount).map { Record(name: String($0)) })
            ]
            var data = try inputs.map { try JSONEncoder().encode($0) }
            data.append(Sample.corrupt)
            data.append(Data(count: Store.maxBytes + 1))
            for bytes in data {
                try bytes.write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: Sample.privateMode], ofItemAtPath: file.path)
                #expect(throws: Problem.self) { try store.read() }
                #expect(throws: Problem.self) { try store.removing(record.id, from: saved) }
                #expect(try Data(contentsOf: file) == bytes)
            }
        }
    }

    @Test("拒绝不安全权限和符号链接，不修改目标文件")
    func privateFileChecks() throws {
        try isolated { store, file in
            let record = Record(name: Sample.first)
            let saved = try store.adding(record, to: store.read())
            let original = try Data(contentsOf: file)
            try FileManager.default.setAttributes([.posixPermissions: Sample.publicMode], ofItemAtPath: file.path)
            #expect(throws: Problem.self) { try store.read() }
            #expect(throws: Problem.self) { try store.removing(record.id, from: saved) }
            try FileManager.default.setAttributes([.posixPermissions: Sample.privateMode], ofItemAtPath: file.path)
            let target = store.home.appending(path: Sample.moved)
            try FileManager.default.moveItem(at: file, to: target)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            #expect(throws: Problem.self) { try store.read() }
            #expect(throws: Problem.self) { try store.removing(record.id, from: saved) }
            #expect(try Data(contentsOf: target) == original)
        }
    }
}
