import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import IsleCore
@testable import IsleStorage

@Suite("Markdown 库的本机授权和目录身份")
struct MarkdownAccessTests {
    private enum Sample {
        static let library = "示例库", home = "授权目录", legacy = "旧库"
        static let parent = "甲组", child = "手册", other = "乙组"
        static let first = "甲客户端", second = "乙客户端"
        static let article = "页面", text = "甲组的记录", updated = "甲组更新后的记录"
        static let secret = "内部", privateText = "乙组的记录", invalidUTF8 = Data([0xff])
        static let proof = "directoryProof", folderMode = 0o700, fileMode = 0o600
        static let picture = "插图.png", side = 8, bits = 8, frames = 1
    }

    private struct Fixture {
        let work: URL
        let store: MCPAccess.Registry
        let book: Library
        let parent: LibraryFolder
        let child: LibraryFolder
        let other: LibraryFolder
        let article: Document
        let secret: Document

        var wiki: URL { book.root.appending(path: LibraryFormat.wiki) }
        var parentURL: URL { wiki.appending(path: parent.name) }
        var childURL: URL { parentURL.appending(path: child.name) }

        func register(_ name: String, roots: Set<UUID>? = nil, images: Bool = false) throws -> MCPAccess.Key {
            let issued = try store.issue(name: name)
            try store.allow(book, for: issued.client, folderIDs: roots, imagePreviews: images)
            return try #require(MCPAccess.Key(issued.token))
        }

        func client(_ name: String = Sample.first) throws -> MCPAccess.Client {
            try #require(try store.catalog().clients.first { $0.name == name })
        }

        // Keep the original directory alive until after replacement to exclude
        // inode reuse. Only this directory changes; descendants keep their IDs.
        func replaceDirectory(_ url: URL) throws {
            let fs = FileManager.default
            let retired = work.appending(path: UUID().uuidString)
            try fs.moveItem(at: url, to: retired)
            try fs.createDirectory(at: url, withIntermediateDirectories: false)
            for name in try fs.contentsOfDirectory(atPath: retired.path) {
                let from = retired.appending(path: name), to = url.appending(path: name)
                if name == MarkdownPolicy.anchor { try fs.copyItem(at: from, to: to) }
                else { try fs.moveItem(at: from, to: to) }
            }
            try fs.removeItem(at: retired)
        }
    }

    private func fixture(_ body: (Fixture) throws -> Void) throws {
        let fs = FileManager.default
        let work = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let home = work.appending(path: Sample.home, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: Sample.folderMode])
        defer { try? fs.removeItem(at: work) }
        let root = work.appending(path: Sample.library, directoryHint: .isDirectory)
        var book = try LibraryStore.createMarkdown(at: root, name: Sample.library)
        let parent = LibraryFolder(name: Sample.parent)
        let child = LibraryFolder(name: Sample.child, parentID: parent.id)
        let other = LibraryFolder(name: Sample.other)
        for folder in [parent, child, other] { book = try LibraryStore.organize(.create(folder), in: book) }
        let article = Document(title: Sample.article, body: Sample.text, folderID: child.id)
        let secret = Document(title: Sample.secret, body: Sample.privateText, folderID: other.id)
        for doc in [article, secret] { book = try LibraryStore.save(doc, in: book) }
        try body(Fixture(work: work, store: .init(home: home), book: book, parent: parent,
                         child: child, other: other, article: article, secret: secret))
    }

    @Test("同一目录树给不同客户端独立授权，范围外损坏的正文不会被读取")
    func separateClients() throws {
        try fixture { f in
            let first = try f.register(Sample.first, roots: [f.parent.id])
            let second = try f.register(Sample.second, roots: [f.other.id], images: true)
            let request = try f.store.authorize(first)
            let reader = try #require(try request.readers().first)
            let other = try #require(try f.store.authorize(second).readers().first)
            #expect(!reader.imagePreviews)
            #expect(other.imagePreviews)
            #expect(try other.load().documents.map(\.id) == [f.secret.id])
            let privatePage = f.wiki.appending(path: f.other.name).appending(path: f.secret.title + MarkdownPolicy.markdown)
            try Sample.invalidUTF8.write(to: privatePage)
            #expect(throws: (any Error).self) { try other.load() }
            let visible = try reader.load()
            #expect(visible.documents.map(\.id) == [f.article.id])
            #expect(Set(visible.folders.map(\.id)) == [f.parent.id, f.child.id])
            try reader.verifyRevision(visible.revision)
            try request.validateForDelivery()
        }
    }

    enum ChangedDirectory: CaseIterable { case root, ancestor, selected, inherited, sibling, missingAnchor }

    @Test("整库、祖先、所选目录及继承目录被替换后不能凭复制的锚点继续读",
          arguments: ChangedDirectory.allCases)
    func replaced(_ change: ChangedDirectory) throws {
        try fixture { f in
            let roots: Set<UUID>? = change == .root ? nil : [change == .inherited ? f.parent.id : f.child.id]
            let key = try f.register(Sample.first, roots: roots)
            let request = try f.store.authorize(key)
            let reader = try #require(try request.readers().first)
            let before = try reader.load()
            try reader.verifyRevision(before.revision)
            switch change {
            case .root: try f.replaceDirectory(f.book.root)
            case .ancestor: try f.replaceDirectory(f.parentURL)
            case .selected, .inherited: try f.replaceDirectory(f.childURL)
            case .sibling: try f.replaceDirectory(f.wiki.appending(path: f.other.name))
            case .missingAnchor:
                try FileManager.default.removeItem(at: f.childURL.appending(path: MarkdownPolicy.anchor))
            }
            try request.validate()
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(throws: Problem.self) { try reader.verifyRevision(before.revision) }
            #expect(throws: Problem.self) { try reader.load() }
        }
    }

    @Test("凭据换发和图片权限修改不会重新绑定替换的目录，撤回后可明确重新授权")
    func explicitReauthorization() throws {
        try fixture { f in
            let key = try f.register(Sample.first, roots: [f.child.id])
            let initial = try f.store.authorize(key)
            let previous = try f.client()
            let old = try #require(previous.grants.first)
            let proof = try #require(old.directoryProof)
            #expect(LibraryFormat.validDigest(proof))
            try f.replaceDirectory(f.childURL)
            let book = try LibraryStore.load(at: f.book.root)
            #expect(try LibraryStore.directoryProof(for: book) != proof)
            #expect(throws: Problem.self) {
                try f.store.allow(book, for: previous, folderIDs: old.folderIDs, imagePreviews: true, replacing: old)
            }
            let issued = try f.store.issue(name: Sample.first, replacing: previous)
            let fresh = try #require(MCPAccess.Key(issued.token))
            #expect(throws: Problem.self) { try initial.validateForDelivery() }
            #expect(issued.client.grants == [old])
            let stale = try #require(try f.store.authorize(fresh).readers().first)
            #expect(throws: Problem.self) { try stale.load() }
            try f.store.revoke(id: book.id, for: issued.client)
            try f.store.allow(book, for: f.client(), folderIDs: old.folderIDs)
            #expect(throws: Problem.self) { try stale.load() }
            let visible = try #require(try f.store.authorize(fresh).readers().first?.load())
            #expect(visible.documents.map(\.id) == [f.article.id])
            #expect(visible.folders.count == 1)
            #expect(visible.folders.first?.parentID == nil)
        }
    }

    @Test("旧授权不能转入 Markdown 库，已绑定授权也不能读取普通库")
    func legacyGrant() throws {
        try fixture { f in
            let raw = ["id": f.book.id.uuidString, "path": f.book.root.path]
            let file = f.store.home.appending(path: MCPAccess.filename)
            try JSONEncoder().encode([raw]).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: Sample.fileMode], ofItemAtPath: file.path)
            let pending = try #require(try f.store.catalog().pending.first)
            #expect(pending.directoryProof == nil)
            #expect(!pending.matches(f.book))
            #expect(throws: Problem.self) { try pending.load() }
            let issued = try f.store.issue(name: Sample.first)
            #expect(throws: Problem.self) { try f.store.allow(f.book, for: issued.client, migrating: pending) }
            #expect(try f.store.catalog().pending == [pending])
            #expect(try f.client().grants.isEmpty)
            let legacy = try LibraryStore.create(at: f.work.appending(path: Sample.legacy), name: Sample.legacy,
                                                 hierarchical: true)
            let proof = try #require(try LibraryStore.directoryProof(for: f.book))
            let swapped = ["id": legacy.id.uuidString, "path": legacy.root.path, Sample.proof: proof]
            let grant = try JSONDecoder().decode(MCPAccess.Grant.self, from: JSONEncoder().encode(swapped))
            #expect(!grant.matches(legacy))
            #expect(throws: Problem.self) { try grant.load() }
            #expect(throws: Problem.self) { try grant.verifyRevision(legacy.revision) }
        }
    }

    @Test("目录摘要拒绝空值、错误类型、非小写十六进制和错误长度")
    func invalidProof() throws {
        let proof = LibraryFormat.sha(Data(Sample.text.utf8))
        let invalid: [Any] = [NSNull(), false, 1, "", proof.uppercased(), String(proof.dropFirst()),
                              proof + "0", String(repeating: "z", count: proof.count)]
        for value in invalid {
            let object: [String: Any] = ["path": FileManager.default.temporaryDirectory.path,
                                         "id": UUID().uuidString, Sample.proof: value]
            let data = try JSONSerialization.data(withJSONObject: object)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(MCPAccess.Grant.self, from: data) }
        }
    }

    @Test("工具检查后、帧写出前正文改变会丢弃旧结果，新请求可读最新版本")
    func changedDuringDelivery() throws {
        try fixture { f in
            let key = try f.register(Sample.first, roots: [f.child.id])
            let request = try f.store.authorize(key)
            let reader = try #require(try request.readers().first)
            let before = try reader.load()
            try reader.verifyRevision(before.revision)
            var article = try #require(f.book.documents.first { $0.id == f.article.id })
            article.body = Sample.updated
            _ = try LibraryStore.save(article, in: f.book)
            try request.validate()
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(try reader.load().documents.first?.body == Sample.updated)
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            let fresh = try f.store.authorize(key)
            let current = try #require(try fresh.readers().first?.load())
            #expect(current.documents.first?.body == Sample.updated)
            try fresh.validateForDelivery()
        }
    }

    @Test("只请求图片也绑定目录身份，复制锚点不能保留图片授权")
    func imageDelivery() throws {
        try fixture { f in
            let data = NSMutableData()
            let output = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString,
                                                                      Sample.frames, nil))
            let context = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side,
                                                 bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(output))
            let image = try NoteImage(bytes: data as Data, name: Sample.picture)
            var article = try #require(f.book.documents.first { $0.id == f.article.id })
            article.body = image.markdown
            let book = try LibraryStore.save(article, in: f.book, images: [image])
            let source = try #require(book.documents.first { $0.id == article.id }?.sources.first)
            let issued = try f.store.issue(name: Sample.first)
            try f.store.allow(book, for: issued.client, folderIDs: [f.child.id], imagePreviews: true)
            let request = try f.store.authorize(MCPAccess.Key(issued.token))
            let reader = try #require(try request.readers().first)
            let photo = try #require(try reader.loadImage(document: article.id, source: source.id, revision: nil))
            #expect(photo.bytes == image.bytes)
            try request.validateForDelivery()
            try f.replaceDirectory(f.childURL)
            #expect(throws: Problem.self) { try request.validateForDelivery() }
            #expect(throws: Problem.self) {
                try reader.loadImage(document: article.id, source: source.id, revision: nil)
            }
        }
    }
}
