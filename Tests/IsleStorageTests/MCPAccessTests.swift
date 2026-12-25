import Darwin
import Foundation
import Testing
import IsleCore
@testable import IsleStorage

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
        static let client = "客户端 A", otherClient = "客户端 B"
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

    private func registered(_ body: (Registry, URL, URL, MCPAccess.Key) throws -> Void) throws {
        try isolated { store, root, file in
            let issued = try store.issue(name: Fixture.client)
            let key = try #require(MCPAccess.Key(issued.token))
            try body(store, root, file, key)
        }
    }

    // Each change advances the client revision. Always use a new snapshot for the next edit.
    private func current(_ store: Registry, named name: String = Fixture.client) throws -> MCPAccess.Client {
        try #require(try store.catalog().clients.first { $0.name == name })
    }

    private func savedGrants(_ file: URL) throws -> [[String: Any]] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let envelope = try #require(json as? [String: Any])
        let clients = try #require(envelope["clients"] as? [[String: Any]])
        return try #require(clients.first?["grants"] as? [[String: Any]])
    }

    @Test("未授权时拒绝且不初始化目录，绝对路径覆盖变量拒绝非法值")
    func noImplicitAccess() throws {
        try isolated { store, root, file in
            #expect(try store.catalog().isEmpty)
            try store.revoke(id: UUID())
            try store.revokeAll()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try Registry(home: root).catalog().isEmpty)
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
        try registered { store, root, file, key in
            let other = Registry(home: store.home)
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            let second = try LibraryStore.create(at: root.deletingLastPathComponent().appending(path: "第二库"), name: "另一库")
            let original = try Data(contentsOf: root.appending(path: Policy.manifest))
            try store.allow(library, for: current(store))
            try store.allow(library, for: current(store))
            try other.allow(second, for: current(other))
            let entries = try current(store).grants
            #expect(entries.map(\.id) == [library.id, second.id])
            let first = try #require(entries.first)
            #expect(first.matches(library) && !first.matches(second))
            #expect(try first.load().id == library.id)
            let info = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(info[.posixPermissions] as? Int == Fixture.permissions)
            let firstRecord = try #require(try savedGrants(file).first as? [String: String])
            #expect(firstRecord == ["id": library.id.uuidString, "path": root.path, "scope": "whole"])
            #expect(try other.authorize(key).readers().map(\.id) == entries.map(\.id))
            try other.revoke(id: library.id)
            try other.revoke(id: library.id)
            #expect(try current(store).grants.map(\.id) == [second.id])
            try store.revokeAll()
            #expect(try other.catalog().isEmpty)
            #expect(throws: Problem.self) { try other.authorize(key) }
            #expect(try Data(contentsOf: root.appending(path: Policy.manifest)) == original)
        }
    }

    @Test("撤回再授予相同权限后，旧请求失效，新请求仍能读取")
    func grantGeneration() throws {
        try registered { store, root, file, key in
            let book = try LibraryStore.create(at: root, name: Fixture.name)
            #expect(try store.authorize(key).readers().isEmpty)
            try store.allow(book, for: current(store))
            let original = try current(store).grants
            let admitted = try store.authorize(key)
            let initial = try admitted.readers()
            let reader = try #require(initial.first)
            try store.allow(book, for: current(store))
            #expect(try store.authorize(key).readers() == initial)
            try reader.verifyRevision(book.revision)
            try store.revoke(id: book.id)
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(try current(store).grants.isEmpty)
            #expect(try store.authorize(key).readers().isEmpty)
            try store.allow(book, for: current(store))
            #expect(try current(store).grants == original)
            let fresh = try store.authorize(key).readers()
            #expect(fresh != initial)
            #expect(throws: Problem.self) { try admitted.validate() }
            #expect(throws: Problem.self) { try admitted.readers() }
            #expect(throws: Problem.self) { try reader.verifyRevision(book.revision) }
            #expect(throws: Problem.self) { try reader.load() }
            let replacement = try #require(fresh.first)
            #expect(try replacement.load().id == book.id)
        }
    }

    @Test("整库纯文字也复核内容版本，内容更新不会伪造授权变更")
    func wholeLibraryRevision() throws {
        try registered { store, root, _, key in
            let book = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(book, for: current(store))
            let reader = try #require(try store.authorize(key).readers().first)
            let old = try reader.load()
            let doc = Document(title: "条目", body: "修订内容")
            let updated = try LibraryStore.save(doc, in: book)
            #expect(try store.authorize(key).readers() == [reader])
            #expect(throws: Problem.self) { try reader.verifyRevision(old.revision) }
            try reader.verifyRevision(updated.revision)
            #expect(try reader.load().documents.first?.id == doc.id)
            #expect(!reader.imagePreviews)
            #expect(throws: Problem.self) {
                try reader.loadImage(document: doc.id, source: UUID(), revision: old.revision)
            }
        }
    }

    @Test("同库授权按客户端隔离，撤回单个客户端不影响另一端，卸载收回所有范围")
    func clientsHaveIndependentScopes() throws {
        try registered { store, root, _, key in
            let other = try store.issue(name: Fixture.otherClient)
            let otherKey = try #require(MCPAccess.Key(other.token))
            let first = LibraryFolder(name: "手册"), second = LibraryFolder(name: "附录")
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            for folder in [first, second] {
                book = try LibraryStore.organize(.create(folder), in: book)
                let doc = Document(title: folder.name, body: folder.name, folderID: folder.id)
                book = try LibraryStore.save(doc, in: book)
            }
            let emptyRequest = try store.authorize(key)
            try store.allow(book, for: current(store), folderIDs: [first.id])
            #expect(throws: Problem.self) { try emptyRequest.validate() }
            try store.allow(book, for: current(store, named: Fixture.otherClient), folderIDs: [second.id], imagePreviews: true)
            let a = try store.authorize(key), b = try store.authorize(otherKey)
            let one = try #require(try a.readers().first)
            let two = try #require(try b.readers().first)
            #expect(!one.imagePreviews)
            #expect(two.imagePreviews)
            #expect(try one.load().documents.map(\.folderID) == [first.id])
            #expect(try two.load().documents.map(\.folderID) == [second.id])
            let previous = try current(store)
            try store.revoke(id: book.id, for: previous)
            #expect(throws: Problem.self) { try a.validate() }
            #expect(throws: Problem.self) { try store.allow(book, for: previous) }
            #expect(try store.authorize(key).readers().isEmpty)
            try b.validate()
            #expect(try b.readers().first?.id == book.id)
            try store.allow(book, for: current(store))
            try store.revoke(id: book.id)
            #expect(try store.authorize(key).readers().isEmpty)
            #expect(try store.authorize(otherKey).readers().isEmpty)
            #expect(throws: Problem.self) { try b.validate() }
        }
    }

    @Test("轮换保留授权，旧凭据与已排队请求失效，删除后同名登记不继承授权")
    func rotateAndRemoveClient() throws {
        try registered { store, root, file, key in
            let book = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(book, for: current(store), imagePreviews: true)
            let request = try store.authorize(key)
            let old = try current(store)
            let rotated = try store.issue(name: old.name, replacing: old)
            let newKey = try #require(MCPAccess.Key(rotated.token))
            let bytes = try Data(contentsOf: file)
            let containsToken = bytes.range(of: Data(rotated.token.utf8)) != nil
            #expect(!containsToken)
            #expect(rotated.client.id == old.id)
            #expect(rotated.client.grants == old.grants)
            #expect(rotated.client.revision != old.revision)
            #expect(throws: Problem.self) { try store.authorize(key) }
            #expect(throws: Problem.self) { try request.readers() }
            #expect(throws: Problem.self) { try store.issue(name: old.name, replacing: old) }
            #expect(throws: Problem.self) { try store.remove(old) }
            let fresh = try store.authorize(newKey)
            #expect(try fresh.readers().first?.imagePreviews == true)
            try store.remove(rotated.client)
            let replacement = try store.issue(name: old.name)
            #expect(replacement.client.id != old.id)
            #expect(try store.authorize(MCPAccess.Key(replacement.token)).readers().isEmpty)
            #expect(throws: Problem.self) { try fresh.validate() }
            #expect(throws: Problem.self) { try store.authorize(newKey) }
        }
    }

    @Test("旧授权只进入待确认列表，不能自动生效或在迁移时扩大范围")
    func pendingRequiresExplicitMigration() throws {
        try isolated { store, root, file in
            let folder = LibraryFolder(name: "公开")
            let empty = try LibraryStore.create(at: root, name: Fixture.name)
            let book = try LibraryStore.organize(.create(folder), in: empty)
            let old: [String: Any] = ["id": book.id.uuidString, "path": root.path, "folderIDs": [folder.id.uuidString]]
            let data = try JSONSerialization.data(withJSONObject: [old])
            try data.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: Fixture.permissions], ofItemAtPath: file.path)
            let legacy = try store.catalog()
            #expect(legacy.clients.isEmpty)
            let pending = try #require(legacy.pending.first)
            #expect(!pending.imagePreviews)
            #expect(try Data(contentsOf: file) == data)
            #expect(throws: Problem.self) { try store.authorize(nil) }
            let first = try store.issue(name: Fixture.client)
            let second = try store.issue(name: Fixture.otherClient)
            let key = try #require(MCPAccess.Key(first.token))
            let otherKey = try #require(MCPAccess.Key(second.token))
            #expect(try store.authorize(key).readers().isEmpty)
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), migrating: pending) }
            #expect(throws: Problem.self) {
                try store.allow(book, for: current(store), folderIDs: pending.folderIDs, imagePreviews: true, migrating: pending)
            }
            #expect(try store.catalog().pending == [pending])
            try store.allow(book, for: current(store), folderIDs: pending.folderIDs, migrating: pending)
            #expect(try store.catalog().pending.isEmpty)
            #expect(try current(store).grants == [pending])
            #expect(try store.authorize(key).readers().first?.load().folders == [folder])
            #expect(throws: Problem.self) {
                try store.allow(book, for: current(store, named: Fixture.otherClient), folderIDs: pending.folderIDs,
                                migrating: pending)
            }
            #expect(try store.authorize(otherKey).readers().isEmpty)
        }
    }

    @Test("非法凭据、重名、越界输入和超过登记上限均拒绝")
    func clientInputValidation() throws {
        try registered { store, _, file, key in
            let original = try Data(contentsOf: file)
            let width = MCPAccess.ClientPolicy.tokenBytes * 2
            for raw in ["", " ", String(repeating: "f", count: width + 1), String(repeating: "x", count: width)] {
                #expect(MCPAccess.Key(raw) == nil)
            }
            let unknown = try #require(MCPAccess.Key(try MCPAccess.Key.generate()))
            #expect(throws: Problem.self) { try store.authorize(unknown) }
            for name in ["", " ", " 前置", "中\n间", String(repeating: "新", count: MCPAccess.nameLimit + 1),
                         Fixture.client.lowercased()] {
                #expect(throws: Problem.self) { try store.issue(name: name) }
            }
            #expect(try Data(contentsOf: file) == original)
            for n in 1..<MCPAccess.clientLimit { _ = try store.issue(name: String(n)) }
            #expect(throws: Problem.self) { try store.issue(name: Fixture.otherClient) }
            #expect(try store.catalog().clients.count == MCPAccess.clientLimit)
            #expect(try store.authorize(key).readers().isEmpty)
        }
    }

    @Test("客户端记录损坏后拒绝新旧请求并保留原文件，仍可撤回全部")
    func invalidClientCatalog() throws {
        try registered { store, root, file, key in
            let book = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(book, for: current(store))
            let request = try store.authorize(key)
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
            let valid = try #require(object as? [String: Any])
            let rows = try #require(valid["clients"] as? [[String: Any]])
            let client = try #require(rows.first)
            let grants = try savedGrants(file)
            var invalid = [[String: Any]]()
            for changes: [String: Any] in [
                ["unexpected": true], ["digest": ""], ["revision": NSNull()],
                ["grants": grants + grants], ["name": ""],
                ["grants": grants.map { $0.filter { $0.key != "scope" } }],
                ["grants": grants.map { $0.merging(["scope": "folders"]) { _, new in new } }],
                ["grants": grants.map { $0.merging(["folderIDs": [UUID().uuidString]]) { _, new in new } }]
            ] {
                let malformed = client.merging(changes) { _, next in next }
                invalid.append(valid.merging(["clients": [malformed]]) { _, next in next })
            }
            invalid.append(valid.merging(["clients": [client, client]]) { _, next in next })
            invalid.append(valid.merging(["unexpected": true]) { _, next in next })
            invalid.append(valid.merging(["schema": MCPAccess.ClientPolicy.schema + 1]) { _, next in next })
            for entry in invalid {
                let bytes = try JSONSerialization.data(withJSONObject: entry)
                try bytes.write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: Fixture.permissions], ofItemAtPath: file.path)
                #expect(throws: Problem.self) { try store.authorize(key) }
                #expect(throws: Problem.self) { try request.readers() }
                #expect(throws: Problem.self) { try store.issue(name: Fixture.otherClient) }
                #expect(try Data(contentsOf: file) == bytes)
            }
            try store.revokeAll()
            #expect(try store.catalog().isEmpty)
        }
    }

    @Test("授权前检查预览版本，授权后能读取新修订，原件库忙时拒绝")
    func revisions() throws {
        try registered { store, root, _, _ in
            let original = try LibraryStore.create(at: root, name: Fixture.name)
            let first = try LibraryStore.save(Document(title: "文档", body: "正文"), in: original)
            #expect(throws: Problem.self) { try store.allow(original, for: current(store)) }
            #expect(try current(store).grants.isEmpty)
            try store.allow(first, for: current(store))
            let entry = try #require(try current(store).grants.first)
            let second = try LibraryStore.save(Document(title: "另一篇", body: "另一段"), in: first)
            #expect(try entry.load().revision == second.revision)
            _ = withExtendedLifetime(try LibraryFiles(root, writing: true)) {
                #expect(throws: Problem.self) { try entry.load() }
            }
            #expect(try entry.load().documents.count == second.documents.count)
        }
    }

    @Test("图片预览默认关闭，开关改变独立生效，旧授权不能覆盖新选择")
    func imagePreviews() throws {
        try registered { store, root, file, _ in
            let folder = LibraryFolder(name: "手册")
            let original = try LibraryStore.create(at: root, name: Fixture.name)
            let book = try LibraryStore.organize(.create(folder), in: original)
            let selections: [Set<UUID>?] = [nil, [folder.id]]
            for roots in selections {
                try store.allow(book, for: current(store), folderIDs: roots)
                let text = try #require(try current(store).grants.first)
                #expect(!text.imagePreviews)
                #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: roots, imagePreviews: true) }
                try store.allow(book, for: current(store), folderIDs: roots, imagePreviews: true, replacing: text)
                let images = try #require(try current(Registry(home: store.home)).grants.first)
                #expect(images.imagePreviews)
                #expect(images.folderIDs == roots)
                #expect(images != text)
                try images.verifyRevision(book.revision)
                #expect(throws: Problem.self) { try images.verifyRevision(original.revision) }
                #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: roots, replacing: text) }
                #expect(try current(store).grants == [images])
                try store.allow(book, for: current(store), folderIDs: roots, imagePreviews: false, replacing: images)
                #expect(try current(store).grants == [text])
                let records = try savedGrants(file)
                #expect(records.first?["imagePreviews"] == nil)
                #expect(throws: Problem.self) {
                    try store.allow(book, for: current(store), folderIDs: roots, imagePreviews: true, replacing: images)
                }
                try store.revoke(id: book.id)
            }
        }
    }

    @Test("旧授权原子收窄、改选、恢复整库，过期确认不能扩大权限或恢复已撤回的库")
    func replaceRange() throws {
        try registered { store, root, file, _ in
            let first = LibraryFolder(name: "手册"), second = LibraryFolder(name: "指南")
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            book = try LibraryStore.organize(.create(first), in: book)
            book = try LibraryStore.organize(.create(second), in: book)
            try store.allow(book, for: current(store))
            let whole = try #require(try current(store).grants.first)
            #expect(whole.folderIDs == nil)
            try store.allow(book, for: current(store), folderIDs: [first.id], replacing: whole)
            let part = try #require(try current(Registry(home: store.home)).grants.first)
            #expect(part.folderIDs == [first.id])
            let bytes = try Data(contentsOf: file)
            let records = try savedGrants(file)
            #expect(records.first?["folderIDs"] as? [String] == [first.id.uuidString])
            #expect(records.first as? [String: String] == nil)
            #expect(!String(decoding: bytes, as: UTF8.self).contains(first.name))
            try store.allow(book, for: current(store), folderIDs: [first.id])
            #expect(throws: Problem.self) { try store.allow(book, for: current(store)) }
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [second.id], replacing: whole) }
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [], replacing: part) }
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [UUID()], replacing: part) }
            #expect(try Data(contentsOf: file) == bytes)
            try store.allow(book, for: current(store), folderIDs: [second.id], replacing: part)
            let changed = try #require(try current(store).grants.first)
            #expect(changed.folderIDs == [second.id])
            try store.allow(book, for: current(store), replacing: changed)
            #expect(try current(store).grants == [whole])
            try store.revoke(id: book.id)
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [first.id], replacing: whole) }
            #expect(try current(store).grants.isEmpty)
        }
    }

    @Test("按标识投影同名分支，隐藏上级、根文档、旁支及不可见引用")
    func subtrees() throws {
        try registered { store, root, _, _ in
            let left = LibraryFolder(name: "归档"), right = LibraryFolder(name: "个人")
            let a = LibraryFolder(name: "笔记", parentID: left.id)
            let b = LibraryFolder(name: a.name, parentID: right.id)
            let child = LibraryFolder(name: "技术资料", parentID: a.id)
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            for folder in [left, right, a, b, child] { book = try LibraryStore.organize(.create(folder), in: book) }
            let hidden = Document(title: "待整理", body: "根目录")
            let outside = Document(title: "每日记录", body: "总结", folderID: right.id)
            let topic = Document(title: "手册", body: "资料", folderID: b.id)
            let guide = Document(title: "介绍", body: "[[手册]] [[每日记录]]", folderID: child.id)
            for doc in [hidden, outside, topic, guide] { book = try LibraryStore.save(doc, in: book) }
            let original = try #require(book.documents.first { $0.id == guide.id })
            #expect(original.references[outside.title] == outside.id)
            try store.allow(book, for: current(store), folderIDs: [a.id, b.id])
            let view = try #require(try current(store).grants.first).load()
            #expect(view.folders.map(\.id) == [a.id, b.id, child.id])
            #expect(view.folders.map(\.parentID) == [nil, nil, a.id])
            #expect(Set(view.documents.map(\.id)) == [topic.id, guide.id])
            let visible = try #require(view.documents.first { $0.id == guide.id })
            #expect(visible.references == [topic.title: topic.id])
            #expect(visible.body == guide.body)
            #expect(try LibraryStore.load(at: root).documents == book.documents)
        }
    }

    @Test("确认时目录或文档位置与预览不一致，即使修订号未变也拒绝保存")
    func staleMembership() throws {
        try registered { store, root, _, _ in
            let folder = LibraryFolder(name: "可读资料")
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            book = try LibraryStore.organize(.create(folder), in: book)
            book = try LibraryStore.save(Document(title: "日报", body: "本机记录"), in: book)
            let url = root.appending(path: Policy.manifest)
            var manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: url))
            manifest.documents[0].folderID = folder.id
            try manifest.encoded().write(to: url)
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [folder.id]) }
            manifest.documents[0].folderID = nil
            manifest.folders?[0].name = "另一目录"
            try manifest.encoded().write(to: url)
            #expect(throws: Problem.self) { try store.allow(book, for: current(store), folderIDs: [folder.id]) }
            #expect(try current(store).grants.isEmpty)
        }
    }

    @Test("先划定范围再读正文和原件，范围外文件缺失不影响可读文档")
    func skipPrivateFiles() throws {
        try registered { store, root, _, _ in
            let fs = FileManager.default
            let branch = LibraryFolder(name: "公开")
            let file = store.home.appending(path: "内部.txt")
            try Data("仅供个人使用".utf8).write(to: file)
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            book = try LibraryStore.organize(.create(branch), in: book)
            let doc = Document(title: "手册", body: "公开正文", folderID: branch.id)
            let report = Document(title: "日报", body: "个人记录")
            book = try LibraryStore.save(doc, in: book)
            book = try LibraryStore.save(report, in: book, importing: [file])
            let manifest = try LibraryFormat.Manifest.validated(Data(contentsOf: root.appending(path: Policy.manifest)))
            let hidden = try #require(manifest.documents.first { $0.id == report.id })
            let source = try #require(hidden.sources.first)
            try fs.removeItem(at: root.appending(path: source.path))
            #expect(throws: Problem.self) { try store.allow(book, for: current(store)) }
            try store.allow(book, for: current(store), folderIDs: [branch.id])
            let grant = try #require(try current(store).grants.first)
            #expect(try grant.load().documents.map(\.id) == [doc.id])
            try fs.removeItem(at: root.appending(path: hidden.path))
            #expect(try grant.load().documents.map(\.id) == [doc.id])
            let visible = try #require(manifest.documents.first { $0.id == doc.id })
            try fs.removeItem(at: root.appending(path: visible.path))
            #expect(throws: Problem.self) { try grant.load() }
        }
    }

    @Test("新增与移入移出按最新目录，授权根改名或移动后保持，旧修订停止返回")
    func followMembership() throws {
        try registered { store, root, _, _ in
            let branch = LibraryFolder(name: "手册"), privateRoot = LibraryFolder(name: "个人")
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            book = try LibraryStore.organize(.create(branch), in: book)
            try store.allow(book, for: current(store), folderIDs: [branch.id])
            let grant = try #require(try current(store).grants.first)
            try grant.verifyRevision(book.revision)
            let child = LibraryFolder(name: "新建", parentID: branch.id)
            for folder in [privateRoot, child] { book = try LibraryStore.organize(.create(folder), in: book) }
            let doc = Document(title: "新文档", body: "内容", folderID: child.id)
            book = try LibraryStore.save(doc, in: book)
            book = try LibraryStore.organize(.moveFolder(branch.id, privateRoot.id), in: book)
            book = try LibraryStore.organize(.rename(branch.id, "更新后的手册"), in: book)
            let loaded = try grant.load()
            #expect(loaded.folders.first?.parentID == nil)
            #expect(loaded.documents.map(\.id) == [doc.id])
            book = try LibraryStore.organize(.moveFolder(child.id, nil), in: book)
            #expect(throws: Problem.self) { try grant.verifyRevision(loaded.revision) }
            #expect(try grant.load().documents.isEmpty)
            book = try LibraryStore.organize(.moveDocuments([doc.id], branch.id), in: book)
            #expect(try grant.load().documents.map(\.id) == [doc.id])
            book = try LibraryStore.organize(.moveDocuments([doc.id], nil), in: book)
            #expect(try grant.load().documents.isEmpty)
            try grant.verifyRevision(book.revision)
            #expect(try current(store).grants == [grant])
        }
    }

    @Test("删除任一授权根会暂停整库，同名重建不继承，重新确认可恢复")
    func removedFolder() throws {
        try registered { store, root, _, _ in
            let first = LibraryFolder(name: "手册"), second = LibraryFolder(name: "记录")
            var book = try LibraryStore.create(at: root, name: Fixture.name)
            for folder in [first, second] { book = try LibraryStore.organize(.create(folder), in: book) }
            try store.allow(book, for: current(store), folderIDs: [first.id, second.id])
            let grant = try #require(try current(store).grants.first)
            book = try LibraryStore.organize(.removeEmpty(first.id), in: book)
            #expect(throws: Problem.self) { try grant.load() }
            let replacement = LibraryFolder(name: first.name)
            book = try LibraryStore.organize(.create(replacement), in: book)
            #expect(throws: Problem.self) { try grant.load() }
            try store.allow(book, for: current(store), folderIDs: [second.id], replacing: grant)
            #expect(try current(store).grants.first?.load().folders == [second])
        }
    }

    @Test("局部授权拒绝空值、重复标识、未知字段、错误格式和超限数组，不能降级为整库")
    func invalidSelections() throws {
        try isolated { store, root, file in
            let client = try store.issue(name: Fixture.client).client
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            let id = UUID().uuidString
            let oversized = (0...MCPAccess.maxFolderRoots).map { _ in UUID().uuidString }
            let invalid: [Any] = [NSNull(), [], id, [id, id.lowercased()], ["invalid"], [id, NSNull()], oversized]
            let base: [String: Any] = ["id": library.id.uuidString, "path": root.path]
            var cases = invalid.map { base.merging(["folderIDs": $0]) { _, next in next } }
            cases.append(base.merging(["folders": [id]]) { _, next in next })
            let invalidImageFlags: [Any] = [NSNull(), 0, 1, "true", "false", [], ["enabled": true]]
            for flag in invalidImageFlags {
                cases.append(base.merging(["imagePreviews": flag]) { _, next in next })
            }
            for entry in cases {
                try JSONSerialization.data(withJSONObject: [entry]).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: Fixture.permissions], ofItemAtPath: file.path)
                #expect(throws: Problem.self) { try store.catalog() }
                #expect(throws: Problem.self) { try store.allow(library, for: client) }
                try store.revokeAll()
            }
        }
    }

    @Test("深层目录乱序与父子重叠去重，拒绝断链、重号和成环")
    func deepTree() throws {
        var nodes = [LibraryFolder(name: "根")]
        for index in 1...Policy.maxTopics {
            nodes.append(LibraryFolder(name: String(index), parentID: nodes.last?.id))
        }
        let ids = Set(nodes.map(\.id))
        let roots: Set<UUID> = [nodes[0].id, nodes[1].id]
        #expect(try MCPAccess.visibleFolders(roots, in: nodes.reversed()) == ids)
        #expect(throws: Problem.self) { try MCPAccess.visibleFolders(roots, in: nodes + [nodes[0]]) }
        nodes[0].parentID = UUID()
        #expect(throws: Problem.self) { try MCPAccess.visibleFolders(roots, in: nodes) }
        nodes[0].parentID = nodes.last?.id
        #expect(throws: Problem.self) { try MCPAccess.visibleFolders(roots, in: nodes) }
    }

    @Test("拒绝同库换路径或同路径换库，支持离线撤回")
    func identity() throws {
        try registered { store, root, _, _ in
            let fs = FileManager.default
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(library, for: current(store))
            let entry = try #require(try current(store).grants.first)
            let moved = root.deletingLastPathComponent().appending(path: "原库")
            try fs.moveItem(at: root, to: moved)
            let relocated = try LibraryStore.load(at: moved)
            #expect(!entry.matches(relocated))
            #expect(throws: Problem.self) { try store.allow(relocated, for: current(store)) }
            let replacement = try LibraryStore.create(at: root, name: Fixture.name)
            #expect(!entry.matches(replacement))
            #expect(throws: Problem.self) { try store.allow(replacement, for: current(store)) }
            #expect(throws: Problem.self) { try store.allow(library, for: current(store)) }
            #expect(throws: Problem.self) { try entry.load() }
            try fs.removeItem(at: root)
            try store.revoke(id: library.id)
            #expect(try current(store).grants.isEmpty)
        }
    }

    @Test("库根或父级换成符号链接后，原授权立即不可用")
    func redirect() throws {
        try registered { store, root, _, _ in
            let fs = FileManager.default
            try fs.createDirectory(at: root, withIntermediateDirectories: false)
            let nested = root.appending(path: "嵌套")
            let library = try LibraryStore.create(at: nested, name: Fixture.name)
            try store.allow(library, for: current(store))
            let entry = try #require(try current(store).grants.first)
            for target in [nested, root] {
                let moved = target.deletingLastPathComponent().appending(path: "备份")
                try fs.moveItem(at: target, to: moved)
                try fs.createSymbolicLink(at: target, withDestinationURL: moved)
                #expect(throws: Problem.self) { try entry.load() }
                #expect(throws: Problem.self) { try store.allow(library, for: current(store)) }
                try fs.removeItem(at: target)
                try fs.moveItem(at: moved, to: target)
            }
        }
    }

    @Test("损坏、路径越界、重复、超限授权拒绝读取，可一次撤回")
    func malformed() throws {
        try isolated { store, root, file in
            let fs = FileManager.default
            let client = try store.issue(name: Fixture.client).client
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
                #expect(throws: Problem.self) { try store.catalog() }
                #expect(throws: Problem.self) { try store.allow(library, for: client) }
                #expect(try Data(contentsOf: file) == bytes)
                try store.revokeAll()
                #expect(try store.catalog().isEmpty)
            }
        }
    }

    @Test("不跟随或清理链接，不接受宽权限文件和其他用户可写目录")
    func unsafeRegistry() throws {
        try isolated { store, root, file in
            let fs = FileManager.default
            let library = try LibraryStore.create(at: root, name: Fixture.name)
            try store.allow(library, for: store.issue(name: Fixture.client).client)
            try fs.setAttributes([.posixPermissions: Fixture.publicFile], ofItemAtPath: file.path)
            #expect(throws: Problem.self) { try store.catalog() }
            try store.revokeAll()
            let manifest = root.appending(path: Policy.manifest)
            let prior = try Data(contentsOf: manifest)
            for symbolic in [true, false] {
                if symbolic { try fs.createSymbolicLink(at: file, withDestinationURL: manifest) }
                else { try fs.linkItem(at: manifest, to: file) }
                #expect(throws: Problem.self) { try store.catalog() }
                #expect(throws: Problem.self) { try store.revokeAll() }
                #expect(fs.fileExists(atPath: file.path))
                try fs.removeItem(at: file)
                #expect(try Data(contentsOf: manifest) == prior)
            }
            try store.allow(library, for: store.issue(name: Fixture.client).client)
            let alias = root.deletingLastPathComponent().appending(path: "链接目录")
            try fs.createSymbolicLink(at: alias, withDestinationURL: store.home)
            #expect(throws: Problem.self) { try Registry(home: alias).revokeAll() }
            try fs.setAttributes([.posixPermissions: Fixture.guestWrite], ofItemAtPath: store.home.path)
            defer { try? fs.setAttributes([.posixPermissions: Fixture.folder], ofItemAtPath: store.home.path) }
            #expect(throws: Problem.self) { try store.catalog() }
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
            let old = try store.catalog()
            #expect(old.pending.count == MCPAccess.maxLibraries)
            #expect(old.clients.isEmpty)
            let issued = try store.issue(name: Fixture.client)
            let key = try #require(MCPAccess.Key(issued.token))
            #expect(try store.authorize(key).readers().isEmpty)
            // A full legacy list does not consume an active client's allowance.
            for index in 0..<MCPAccess.maxLibraries {
                let path = store.home.appending(path: String(index), directoryHint: .isDirectory)
                let book = try LibraryStore.create(at: path, name: Fixture.name)
                try store.allow(book, for: current(store))
            }
            #expect(try store.authorize(key).readers().count == MCPAccess.maxLibraries)
            #expect(try store.catalog().pending == old.pending)
            let full = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try store.allow(library, for: current(store)) }
            let fd = try BackupDestination.openDirectory(store.home)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try store.catalog() }
            #expect(throws: Problem.self) { try store.authorize(key) }
            #expect(throws: Problem.self) { try store.revokeAll() }
            #expect(try Data(contentsOf: file) == full)
        }
    }
}
