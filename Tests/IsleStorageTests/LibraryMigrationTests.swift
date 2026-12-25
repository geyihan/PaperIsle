import Darwin
import Foundation
import ImageIO
import IsleCore
@testable import IsleStorage
import Testing
import UniformTypeIdentifiers

@Suite("旧库转换、继续与回退", .timeLimit(.minutes(1)))
struct LibraryMigrationTests {
    private enum Sample {
        static let name = "练习库", title = "记录", body = "第一段\r\n第二段", update = "后续改动"
        static let folder = "上层", sub = "细节", target = "地点", note = "行程"
        static let spare = "私人文件.txt", tags = ["旅途"], attributes = ["天气": "晴"]
        static let image = "石桥.png", side = 8, bits = 8, count = 1
        static let maximumSkew = 0.000_001
    }
    private let fs = FileManager.default

    private func fixture(hierarchical: Bool = false, _ run: (Library) throws -> Void) throws {
        let parent = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: parent) }
        let root = parent.appending(path: Sample.name, directoryHint: .isDirectory)
        let initial = try LibraryStore.create(at: root, name: Sample.name, hierarchical: hierarchical)
        let doc = Document(title: Sample.title, body: Sample.body)
        try run(LibraryStore.save(doc, in: initial))
    }

    private func image() throws -> NoteImage {
        let data = NSMutableData()
        let out = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, Sample.count, nil))
        let pixels = try #require(CGContext(data: nil, width: Sample.side, height: Sample.side,
                                           bitsPerComponent: Sample.bits, bytesPerRow: .zero,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        CGImageDestinationAddImage(out, try #require(pixels.makeImage()), nil)
        try #require(CGImageDestinationFinalize(out))
        return try NoteImage(bytes: data as Data, name: Sample.image)
    }

    @Test("预检不写盘，平铺库及分层库原位切换、独立重开和回退", arguments: [false, true])
    func roundTrip(hierarchical: Bool) throws {
        try fixture(hierarchical: hierarchical) { old in
            let marker = old.root.appending(path: Policy.manifest)
            let bytes = try Data(contentsOf: marker)
            let spare = old.root.appending(path: Sample.spare)
            try Data(Sample.body.utf8).write(to: spare)
            let plan = try LibraryMigration.inspect(old)
            #expect(plan.nextStep == .backup && plan.requiredBytes > 0)
            #expect(!fs.fileExists(atPath: plan.directory.path))
            #expect(try Data(contentsOf: marker) == bytes)
            let value = try plan.run(beforeSwitch: {})
            let current = try LibraryStore.load(at: old.root)
            try LibraryMigration.requireSame(value, current)
            try MigrationContent.verify(old, current)
            #expect(value.root == old.root)
            #expect(try LibraryOpening.inspect(old.root)?.library.revision == value.revision)
            let doc = try #require(current.documents.first)
            let original = try #require(old.documents.first)
            #expect(abs(doc.modified.timeIntervalSince(original.modified)) <= Sample.maximumSkew)
            #expect(throws: Problem.self) { try LibraryStore.save(original, in: old) }
            try LibraryMigration.requireSame(old, LibraryBackup.inspect(at: plan.backup).library)
            try LibraryMigration.requireSame(old, LibraryStore.load(at: plan.alternate))
            #expect(!fs.fileExists(atPath: spare.path))
            let rollback = try LibraryMigration.inspect(value)
            #expect(rollback.rollback && rollback.nextStep == .verify)
            let restored = try rollback.run(beforeSwitch: {})
            try LibraryMigration.requireSame(old, restored)
            #expect(try Data(contentsOf: marker) == bytes)
            #expect(try Data(contentsOf: spare) == Data(Sample.body.utf8))
            try LibraryMigration.requireSame(value, LibraryStore.load(at: plan.alternate))
            let again = try LibraryMigration.inspect(restored)
            #expect(again.nextStep == .verify)
            _ = try again.run(beforeSwitch: {})
        }
    }

    @Test("两层目录、手工顺序及双链、图片和共享原件均经实际读回", arguments: [false, true])
    func content(hierarchical: Bool) throws {
        try fixture(hierarchical: hierarchical) { base in
            let folder = LibraryFolder(name: Sample.folder)
            let inner = LibraryFolder(name: Sample.sub, parentID: folder.id)
            let tree = try LibraryStore.organize(.create(inner), in: LibraryStore.organize(.create(folder), in: base))
            let photo = try image()
            let target = Document(title: Sample.target, body: photo.markdown, folderID: inner.id)
            let saved = try LibraryStore.save(target, in: tree, images: [photo])
            let note = Document(title: Sample.note, body: photo.markdown + "\n[[\(Sample.target)]]",
                                folderID: inner.id, tags: Sample.tags, attributes: Sample.attributes)
            let pair = try LibraryStore.save(note, in: saved, images: [photo])
            let ordered = try LibraryStore.organize(.orderDocuments(inner.id, [note.id, target.id]), in: pair)
            let plan = try LibraryMigration.inspect(ordered)
            #expect(plan.originalCount == Sample.count)
            let current = try plan.run(beforeSwitch: {})
            try MigrationContent.verify(ordered, current)
            let doc = try #require(current.documents.first { $0.id == note.id })
            #expect(doc.position == .zero && doc.references[Sample.target] == target.id)
            let source = try #require(doc.sources.first)
            #expect(try LibraryStore.noteImage(source, document: doc.id, in: current) == photo.bytes)
            let wiki = current.root.appending(path: LibraryFormat.wiki).appending(path: folder.name).appending(path: inner.name)
            let file = wiki.appending(path: note.title + MarkdownPolicy.markdown)
            let images = wiki.appending(path: note.title + WikiLayout.assets)
            let pic = try #require(try fs.contentsOfDirectory(at: images, includingPropertiesForKeys: nil).first)
            #expect(try Data(contentsOf: pic) == photo.bytes)
            #expect(try String(contentsOf: file, encoding: .utf8).contains(WikiLayout.assets))
            try Data(Sample.update.utf8).write(to: pic, options: .atomic)
            #expect(throws: Problem.self) { try LibraryMigration.inspect(current) }
        }
    }

    @Test("含同名目标的手工绑定按 UUID 保留，旧清单解析器拒绝新版标记")
    func binding() throws {
        try fixture { base in
            let left = Document(title: Sample.target, body: Sample.body)
            let right = Document(title: Sample.target, body: Sample.update)
            let note = Document(title: Sample.note, body: "[[\(Sample.target)]]")
            var current = base
            for doc in [left, right, note] { current = try LibraryStore.save(doc, in: current) }
            let change = WikiLinks.Change.bind(label: Sample.target, targetID: right.id)
            let draft = try WikiLinks.preview(change, sourceID: note.id, in: current)
            let bound = try LibraryStore.save(draft.document, in: current, links: .manual(change))
            let plan = try LibraryMigration.inspect(bound)
            let moved = try plan.run(beforeSwitch: {})
            let reopened = try LibraryStore.load(at: moved.root)
            #expect(reopened.documents.first { $0.id == note.id }?.references[Sample.target] == right.id)
            let marker = try Data(contentsOf: moved.root.appending(path: Policy.manifest))
            #expect(throws: (any Error).self) { try LibraryFormat.Manifest.validated(marker) }
        }
    }

    @Test("转换开始后取消，重开直接从已校验备份继续")
    func interrupted() async throws {
        let parent = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: parent) }
        let old = try LibraryStore.create(at: parent.appending(path: Sample.name, directoryHint: .isDirectory), name: Sample.name)
        let plan = try LibraryMigration.inspect(old)
        let stop = Task.detached {
            try plan.run(progress: { step in
                if step == .convert { withUnsafeCurrentTask { $0?.cancel() } }
            }, beforeSwitch: { Issue.record("不应切换") })
        }
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(!fs.fileExists(atPath: plan.alternate.path))
        let id = try LibraryBackup.inspect(at: plan.backup).id
        let resume = try LibraryMigration.inspect(old)
        #expect(resume.nextStep == .convert)
        let value = try resume.run(beforeSwitch: {})
        #expect(value.markdownNative)
        #expect(try LibraryBackup.inspect(at: plan.backup).id == id)
    }

    @Test("备份损坏、跳转目录被替换时拒绝回退")
    func unsafeRecovery() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            let current = try plan.run(beforeSwitch: {})
            let preview = try LibraryMigration.inspect(current)
            let moved = plan.directory.appending(path: Sample.folder)
            try fs.moveItem(at: plan.alternate, to: moved)
            try fs.createSymbolicLink(at: plan.alternate, withDestinationURL: moved)
            #expect(throws: Problem.self) { try preview.run(beforeSwitch: {}) }
            #expect(throws: Problem.self) { try LibraryMigration.inspect(current) }
            try fs.removeItem(at: plan.alternate)
            try fs.moveItem(at: moved, to: plan.alternate)
            try Data(Sample.update.utf8).write(to: plan.backup.appending(path: BackupRecord.metadataName), options: .atomic)
            #expect(throws: Problem.self) { try preview.run(beforeSwitch: {}) }
            try LibraryMigration.requireSame(current, LibraryStore.load(at: current.root))
        }
    }

    @Test("切换被否决时不碰原库，重启复用核验过的备份和副本")
    func vetoAndResume() throws {
        try fixture { original in
            let plan = try LibraryMigration.inspect(original)
            #expect(throws: CancellationError.self) {
                try plan.run { throw CancellationError() }
            }
            try LibraryMigration.requireSame(original, LibraryStore.load(at: original.root))
            let id = try LibraryBackup.inspect(at: plan.backup).id
            let resume = try LibraryMigration.inspect(original)
            #expect(resume.nextStep == .verify)
            let next = try resume.run(beforeSwitch: {})
            #expect(next.markdownNative)
            #expect(try LibraryBackup.inspect(at: plan.backup).id == id)
        }
    }

    @Test("预检后修改、根目录替换或目标名称被占用均不能覆盖")
    func stale() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            try fs.createDirectory(at: plan.directory, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try plan.run(beforeSwitch: {}) }
            try fs.removeItem(at: plan.directory)
            let sibling = old.root.deletingLastPathComponent().appending(path: Sample.folder)
            try fs.moveItem(at: old.root, to: sibling)
            try fs.copyItem(at: sibling, to: old.root)
            #expect(throws: Problem.self) { try plan.run(beforeSwitch: {}) }
            let next = try LibraryMigration.inspect(old)
            let changed = try LibraryStore.save(Document(title: Sample.note, body: Sample.update), in: old)
            #expect(throws: Problem.self) { try next.run(beforeSwitch: {}) }
            try LibraryMigration.requireSame(changed, LibraryStore.load(at: old.root))
        }
    }

    @Test("撤权期间改写候选正文后，拒绝交换并保留原目录")
    func replacementInCommitWindow() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            let article = plan.alternate.appending(path: LibraryFormat.wiki).appending(path: Sample.title + MarkdownPolicy.markdown)
            #expect(throws: Problem.self) {
                try plan.run {
                    try Data(Sample.update.utf8).write(to: article, options: .atomic)
                }
            }
            #expect(try Data(contentsOf: article) == Data(Sample.update.utf8))
            try LibraryMigration.requireSame(old, LibraryStore.load(at: old.root))
        }
    }

    @Test("另一个同标识副本不能挪用原库的回退目录")
    func siblingCopy() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            let migrated = try plan.run(beforeSwitch: {})
            let sibling = old.root.deletingLastPathComponent().appending(path: Sample.folder, directoryHint: .isDirectory)
            try fs.copyItem(at: migrated.root, to: sibling)
            let copy = try LibraryStore.load(at: sibling)
            #expect(throws: Problem.self) { try LibraryMigration.inspect(copy) }
            _ = try LibraryMigration.inspect(migrated).run(beforeSwitch: {})
            #expect(try LibraryStore.load(at: sibling).markdownNative)
        }
    }

    @Test("回退保留迁移后新写的数据，旧库不得误用过时副本")
    func rollbackEdits() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            let current = try plan.run(beforeSwitch: {})
            let rollback = try LibraryMigration.inspect(current)
            let changed = try LibraryStore.save(Document(title: Sample.note, body: Sample.update), in: current)
            #expect(throws: Problem.self) { try rollback.run(beforeSwitch: {}) }
            let fresh = try LibraryMigration.inspect(changed)
            let result = try fresh.run(beforeSwitch: {})
            try LibraryMigration.requireSame(old, result)
            try LibraryMigration.requireSame(changed, LibraryStore.load(at: plan.alternate))
            #expect(throws: Problem.self) { try LibraryMigration.inspect(result) }
        }
    }

    @Test("同步到不同父目录后独立重开和回退，不改变原设备的目录")
    func independentCopy() throws {
        try fixture(hierarchical: true) { original in
            let plan = try LibraryMigration.inspect(original)
            let migrated = try plan.run(beforeSwitch: {})
            let peer = original.root.deletingLastPathComponent().appending(path: Sample.sub, directoryHint: .isDirectory)
            try fs.createDirectory(at: peer, withIntermediateDirectories: false)
            let root = peer.appending(path: original.root.lastPathComponent, directoryHint: .isDirectory)
            try fs.copyItem(at: original.root, to: root)
            try fs.copyItem(at: plan.directory, to: peer.appending(path: plan.directory.lastPathComponent))
            let remote = try #require(try LibraryOpening.inspect(root)?.library)
            try MigrationContent.verify(original, remote)
            let recovered = try LibraryMigration.inspect(remote).run(beforeSwitch: {})
            try LibraryMigration.requireSame(original, recovered)
            try LibraryMigration.requireSame(migrated, LibraryStore.load(at: original.root))
        }
    }

    @Test("中途停止后原库已被继续编辑，不覆盖或复用过时备份")
    func staleCheckpoint() throws {
        try fixture { old in
            let plan = try LibraryMigration.inspect(old)
            #expect(throws: CancellationError.self) { try plan.run { throw CancellationError() } }
            let archive = try LibraryBackup.inspect(at: plan.backup)
            let later = try LibraryStore.save(Document(title: Sample.note, body: Sample.update), in: old)
            #expect(throws: Problem.self) { try LibraryMigration.inspect(later) }
            #expect(try LibraryBackup.inspect(at: plan.backup).id == archive.id)
            try LibraryMigration.requireSame(later, LibraryStore.load(at: old.root))
        }
    }
}
