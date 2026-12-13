import Foundation
import Testing
@testable import IsleCore

@Suite("本机 MCP 授权")
struct AccessTests {
    private func withStore(_ body: (URL, URL) throws -> Void) throws {
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        try body(work.appending(path: "示例库"), work.appending(path: "test-mcp-access.json"))
    }

    @Test("默认拒绝，写入授权、即时撤回与重复操作")
    func grantAndRevoke() throws {
        try withStore { root, file in
            let lib = try LibraryStore.create(at: root, name: "测试")
            #expect(try MCPAccess.read(from: file).isEmpty)
            try MCPAccess.change(true, root: root, file: file, expectedID: lib.id)
            try MCPAccess.change(true, root: root, file: file)
            let granted = try MCPAccess.read(from: file)
            #expect(granted.count == 1)
            #expect(try granted.first?.load().id == lib.id)
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
            try MCPAccess.change(false, root: root, file: file)
            #expect(try MCPAccess.read(from: file).isEmpty)
        }
    }

    @Test("拒绝同一库的重复路径授权和路径上的身份替换，支持离线撤回")
    func identity() throws {
        try withStore { root, file in
            let lib = try LibraryStore.create(at: root, name: "一个库")
            try MCPAccess.change(true, root: root, file: file)
            let entry = try #require(try MCPAccess.read(from: file).first)
            let moved = root.deletingLastPathComponent().appending(path: "原库")
            try FileManager.default.moveItem(at: root, to: moved)
            #expect(throws: Problem.self) { try MCPAccess.change(true, root: moved, file: file) }
            _ = try LibraryStore.create(at: root, name: "另一个库")
            #expect(throws: Problem.self) { try MCPAccess.change(true, root: root, file: file, expectedID: lib.id) }
            #expect(throws: Problem.self) { try entry.load() }
            try FileManager.default.removeItem(at: root)
            try MCPAccess.revoke(id: lib.id, file: file)
            #expect(try MCPAccess.read(from: file).isEmpty)
        }
    }

    @Test("损坏、目录替换、跨目录链接及越界授权失败")
    func malformed() throws {
        try withStore { root, file in
            let lib = try LibraryStore.create(at: root, name: "测试")
            try MCPAccess.change(true, root: root, file: file)
            let entry = try #require(try MCPAccess.read(from: file).first)
            let moved = root.deletingLastPathComponent().appending(path: "原库")
            try FileManager.default.moveItem(at: root, to: moved)
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: moved)
            #expect(throws: Problem.self) { try entry.load() }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved.appending(path: Policy.manifest))
            #expect(throws: Problem.self) { try MCPAccess.read(from: file) }
            try FileManager.default.removeItem(at: file)
            for payload in [
                Data("not-json".utf8),
                Data(repeating: 0, count: MCPAccess.maxBytes + 1),
                try JSONEncoder().encode([entry, entry]),
                try JSONEncoder().encode([MCPAccess.Grant(id: lib.id, path: "../外部库")])
            ] {
                try payload.write(to: file)
                #expect(throws: Problem.self) { try MCPAccess.read(from: file) }
            }
        }
    }
}
