import Darwin
import Foundation
import Testing
@testable import IsleCore

@Suite("本机 MCP 只读授权")
struct MCPAccessTests {
    private typealias Registry = MCPAccess.Registry

    private enum Fixture {
        static let permissions = 0o600
        static let folder = 0o700
        static let publicFile = 0o644
        static let guestWrite = 0o722
        static let file = MCPAccess.filename
        static let name = "示例"
    }

    private func isolated(_ body: (Registry, URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let home = work.appending(path: "用户目录", directoryHint: .isDirectory)
        let root = work.appending(path: "示例库", directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: Fixture.folder])
        defer { try? fs.removeItem(at: work) }
        try body(Registry(home: home), root, home.appending(path: Fixture.file))
    }

    @Test("未授权时拒绝且不初始化目录，绝对路径覆盖变量拒绝非法值")
    func noImplicitAccess() throws {
        try isolated { store, root, file in
            #expect(try store.grants().isEmpty)
            try store.revoke(id: UUID())
            try store.revokeAll()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try Registry(home: root).grants().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.path))
            #expect(try MCPAccess.home(override: store.home.path).path == store.home.path)
            for bad in ["", "/", "temp", "~/Library", "../", "/a/./b", "/a/../b", "/a//b", "/a\nx",
                        "/a\0x", "/" + String(repeating: "X", count: Int(PATH_MAX))] {
                #expect(throws: Problem.self) { try MCPAccess.home(override: bad) }
            }
        }
    }

    @Test("按库授权与幂等撤回，跨实例刷新且授权记录没有文档内容")
    func grantAndRevoke() throws {
        try isolated { store, root, file in
            let other = Registry(home: store.home)
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            let second = try LibraryStore.create(at: root.deletingLastPathComponent().appending(path: "第二库"), name: "另一库")
            let original = try Data(contentsOf: root.appending(path: Policy.manifest))
            try store.allow(library)
            try store.allow(library)
            try other.allow(second)
            let entries = try store.grants()
            #expect(entries.map(\.id) == [library.id, second.id])
            let first = try #require(entries.first)
            #expect(first.matches(library) && !first.matches(second))
            #expect(try first.load().id == library.id)
            let info = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(info[.posixPermissions] as? Int == Fixture.permissions)
            let data = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: file))
            #expect(data.first == ["id": library.id.uuidString, "path": root.path])
            try other.revoke(id: library.id)
            try other.revoke(id: library.id)
            #expect(try store.grants().map(\.id) == [second.id])
            try store.revokeAll()
            #expect(try other.grants().isEmpty)
            #expect(try Data(contentsOf: root.appending(path: Policy.manifest)) == original)
        }
    }

    @Test("授权前检查预览版本，授权后能读取新修订，原件库忙时拒绝")
    func revisions() throws {
        try isolated { store, root, _ in
            let original = try LibraryStore.create(at: root, name: Fixture.name)
            let first = try LibraryStore.save(Document(title: "文档", body: "正文"), in: original)
            #expect(throws: Problem.self) { try store.allow(original) }
            #expect(try store.grants().isEmpty)
            try store.allow(first)
            let entry = try #require(try store.grants().first)
            let second = try LibraryStore.save(Document(title: "另一篇", body: "另一段"), in: first)
            #expect(try entry.load().revision == second.revision)
            _ = withExtendedLifetime(try LibraryFiles(root, writing: true)) {
                #expect(throws: Problem.self) { try entry.load() }
            }
            #expect(try entry.load().documents.count == second.documents.count)
        }
    }

    @Test("拒绝同库换路径或同路径换库，支持离线撤回")
    func identity() throws {
        try isolated { store, root, _ in
            let fs = FileManager.default
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(library)
            let entry = try #require(try store.grants().first)
            let moved = root.deletingLastPathComponent().appending(path: "原库")
            try fs.moveItem(at: root, to: moved)
            let relocated = try LibraryStore.load(at: moved)
            #expect(!entry.matches(relocated))
            #expect(throws: Problem.self) { try store.allow(relocated) }
            let replacement = try LibraryStore.create(at: root, name: Fixture.name)
            #expect(!entry.matches(replacement))
            #expect(throws: Problem.self) { try store.allow(replacement) }
            #expect(throws: Problem.self) { try store.allow(library) }
            #expect(throws: Problem.self) { try entry.load() }
            try fs.removeItem(at: root)
            try store.revoke(id: library.id)
            #expect(try store.grants().isEmpty)
        }
    }

    @Test("库根或父级换成符号链接后，原授权立即不可用")
    func redirect() throws {
        try isolated { store, root, _ in
            let fs = FileManager.default
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
            let nested = root.appending(path: "嵌套")
            let library = try LibraryStore.create(at: nested, name: Fixture.name)
            try store.allow(library)
            let entry = try #require(try store.grants().first)
            for target in [nested, root] {
                let moved = target.deletingLastPathComponent().appending(path: "备份")
                try fs.moveItem(at: target, to: moved)
                try fs.createSymbolicLink(at: target, withDestinationURL: moved)
                #expect(throws: Problem.self) { try entry.load() }
                #expect(throws: Problem.self) { try store.allow(library) }
                try fs.removeItem(at: target)
                try fs.moveItem(at: moved, to: target)
            }
        }
    }

    @Test("损坏、路径越界、重复、超限授权拒绝读取，可一次撤回")
    func malformed() throws {
        try isolated { store, root, file in
            let fs = FileManager.default
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            let entry = ["id": library.id.uuidString, "path": root.path]
            let many = (0...MCPAccess.maxLibraries).map { ["id": UUID().uuidString, "path": root.appending(path: String($0)).path] }
            let invalidLists = [
                many, [entry, entry], [entry, ["id": UUID().uuidString, "path": root.path]],
                [entry, ["id": library.id.uuidString, "path": store.home.path]],
                [["id": "bad", "path": root.path]], [["id": library.id.uuidString, "path": "../外部库"]],
                [["id": library.id.uuidString, "path": root.path, "enabled": "false"]]
            ]
            let invalid = [Data(), Data("not-json".utf8), Data(repeating: 0, count: MCPAccess.maxBytes + 1)]
                + (try invalidLists.map { try JSONEncoder().encode($0) })
            for bytes in invalid {
                try bytes.write(to: file)
                try fs.setAttributes([.posixPermissions: Fixture.permissions], ofItemAtPath: file.path)
                #expect(throws: Problem.self) { try store.grants() }
                #expect(throws: Problem.self) { try store.allow(library) }
                #expect(try Data(contentsOf: file) == bytes)
                try store.revokeAll()
                #expect(try store.grants().isEmpty)
            }
        }
    }

    @Test("不跟随或清理链接，不接受宽权限文件和其他用户可写目录")
    func unsafeRegistry() throws {
        try isolated { store, root, file in
            let fs = FileManager.default
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(library)
            try fs.setAttributes([.posixPermissions: Fixture.publicFile], ofItemAtPath: file.path)
            #expect(throws: Problem.self) { try store.grants() }
            try store.revokeAll()
            let manifest = root.appending(path: Policy.manifest)
            let prior = try Data(contentsOf: manifest)
            for symbolic in [true, false] {
                if symbolic { try fs.createSymbolicLink(at: file, withDestinationURL: manifest) }
                else { try fs.linkItem(at: manifest, to: file) }
                #expect(throws: Problem.self) { try store.grants() }
                #expect(throws: Problem.self) { try store.revokeAll() }
                #expect(fs.fileExists(atPath: file.path))
                try fs.removeItem(at: file)
                #expect(try Data(contentsOf: manifest) == prior)
            }
            try store.allow(library)
            let alias = root.deletingLastPathComponent().appending(path: "链接目录")
            try fs.createSymbolicLink(at: alias, withDestinationURL: store.home)
            #expect(throws: Problem.self) { try Registry(home: alias).revokeAll() }
            try fs.setAttributes([.posixPermissions: Fixture.guestWrite], ofItemAtPath: store.home.path)
            defer { try? fs.setAttributes([.posixPermissions: Fixture.folder], ofItemAtPath: store.home.path) }
            #expect(throws: Problem.self) { try store.grants() }
            #expect(throws: Problem.self) { try store.revokeAll() }
        }
    }

    @Test("并发锁冲突不丢失授权，清单已满时拒绝追加")
    func busyAndCapacity() throws {
        try isolated { store, root, file in
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            let entries = (0..<MCPAccess.maxLibraries).map { ["id": UUID().uuidString, "path": root.appending(path: String($0)).path] }
            let data = try JSONEncoder().encode(entries)
            try data.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: Fixture.permissions], ofItemAtPath: file.path)
            #expect(try store.grants().count == MCPAccess.maxLibraries)
            #expect(throws: Problem.self) { try store.allow(library) }
            let fd = try BackupDestination.openDirectory(store.home)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try store.grants() }
            #expect(throws: Problem.self) { try store.revokeAll() }
            #expect(try Data(contentsOf: file) == data)
        }
    }
}
