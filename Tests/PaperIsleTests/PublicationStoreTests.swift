import Foundation
import Darwin
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct PublicationStoreTests {
    private struct Fixture {
        let root: URL
        let home: URL
        let destination: URL
        let library: Library
        let store: PublicationStore
        var file: URL { home.appending(path: PublicationPolicy.file) }

        init() throws {
            let fs = FileManager.default
            root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            home = root.appending(path: "用户", directoryHint: .isDirectory)
            destination = root.appending(path: "部门", directoryHint: .isDirectory)
            try fs.createDirectory(at: home, withIntermediateDirectories: true)
            try fs.createDirectory(at: destination, withIntermediateDirectories: false)
            let empty = try LibraryStore.create(at: home.appending(path: "Library"), name: "交付手册")
            library = try LibraryStore.save(Document(title: "保密文档名", body: "个人记录不进入发布关联"), in: empty)
            store = try PublicationStore.load(home: home)
        }

        func plan() throws -> PublicationPlan {
            try store.prepare(library, folderID: nil, to: destination, mounts: [])
        }

        func first() throws -> PublicationStore.Result {
            try store.commit(plan(), mounts: [])
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func restartAndForgetPreserveBothLibraries() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = try f.plan()
        #expect(!FileManager.default.fileExists(atPath: f.file.path))
        let result = try f.store.commit(plan, mounts: [])
        let current = try PublicationStore.load(home: f.home)
        let record = try #require(current.record(for: f.library.id, folderID: nil))
        let serialized = try String(contentsOf: f.file, encoding: .utf8)
        #expect(!serialized.contains("保密文档名") && !serialized.contains("个人记录不进入发布关联"))
        #expect(record.id != f.library.id && record.id == result.library.id)
        #expect(!record.pending && record.revision == result.library.revision)
        let attrs = try FileManager.default.attributesOfItem(atPath: f.file.path)
        #expect(attrs[.posixPermissions] as? Int == Desktop.privateFileMode)
        let other = f.root.appending(path: "另一个目标")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        #expect(throws: Problem.self) { try current.prepare(f.library, folderID: nil, to: other, mounts: []) }
        let next = try current.forgetting(record)
        #expect(next.items.isEmpty)
        #expect(throws: Problem.self) { try current.forgetting(record) }
        #expect(try LibraryStore.load(at: f.destination).revision == record.revision)
        #expect(try LibraryStore.load(at: f.library.root).revision == f.library.revision)
        #expect(throws: Problem.self) { try next.prepare(f.library, folderID: nil, to: f.destination, mounts: []) }
    }

    @Test func validatesMountedPathsAndRecordIdentity() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let nested = f.home.appending(path: "其他")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        #expect(throws: Problem.self) { try f.store.prepare(f.library, folderID: nil, to: nested, mounts: []) }
        let writable = Mount(id: UUID(), path: f.destination.path, mode: .editor)
        #expect(throws: Problem.self) { try f.store.prepare(f.library, folderID: nil, to: f.destination, mounts: [writable]) }
        let result = try f.first()
        var receiver = Shelf(library: result.library, mode: .readOnly).mount
        let plan = try result.store.prepare(f.library, folderID: nil, to: f.destination, mounts: [receiver])
        #expect(plan.previous?.id == result.library.id)
        receiver.mode = .editor
        #expect(throws: Problem.self) { try result.store.commit(plan, mounts: [receiver]) }
        let clone = try LibraryStore.export(f.library, to: f.root.appending(path: "来源副本"))
        #expect(throws: Problem.self) { try result.store.prepare(clone, folderID: nil, to: f.destination, mounts: []) }
        for path in ["/", "a/b", "/a/../b", "/a/./b", "/x\0y", "/换\n行", "/" + String(repeating: "a", count: Int(PATH_MAX))] {
            #expect(throws: Problem.self) { try PublicationPolicy.validate(path: path) }
        }
        #expect(PublicationPolicy.intersects(URL(fileURLWithPath: "/tmp/Share"), URL(fileURLWithPath: "/private/tmp/share/Inside")))
        #expect(!PublicationPolicy.intersects(URL(fileURLWithPath: "/tmp/share"), URL(fileURLWithPath: "/tmp/share2")))
    }

    @Test func fileChangedWithoutRevisionAndConcurrentWritersFailClosed() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let second = f.root.appending(path: "其他目标")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let stale = try f.store.prepare(f.library, folderID: nil, to: second, mounts: [])
        let result = try f.first()
        #expect(throws: Problem.self) { try f.store.commit(stale, mounts: []) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: second.path).isEmpty)
        let targetFile = f.destination.appending(path: Policy.manifest)
        var bytes = try Data(contentsOf: targetFile)
        bytes.append(Data("\n".utf8))
        try bytes.write(to: targetFile, options: .atomic)
        #expect(try LibraryStore.load(at: f.destination).revision == result.library.revision)
        #expect(throws: Problem.self) { try result.store.prepare(f.library, folderID: nil, to: f.destination, mounts: []) }
        #expect(try Data(contentsOf: targetFile) == bytes)
    }

    @Test func pendingRecordResolvesOnlyToPriorOrReviewedTarget() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let result = try f.first()
        let old = try #require(result.store.items.first)
        let updated = try LibraryStore.organize(.renameLibrary("新手册"), in: f.library)
        let plan = try result.store.prepare(updated, folderID: nil, to: f.destination, mounts: [])
        let new = PublicationRecord.Version(revision: plan.preview.revision, digest: plan.manifestDigest,
                                            name: updated.name, documentCount: updated.documents.count, date: Date())
        let pending = PublicationRecord(id: old.id, sourceID: old.sourceID, sourcePath: old.sourcePath,
                                        folderID: nil, path: old.path, version: new, pending: true, prior: old.version)
        struct Archive: Encodable {
            let schema = PublicationPolicy.schema
            let items: [PublicationRecord]
        }
        let checkpoint = try JSONEncoder().encode(Archive(items: [pending]))
        func recover() throws -> PublicationRecord {
            try checkpoint.write(to: f.file, options: .atomic)
            let store = try PublicationStore.load(home: f.home)
            let preview = try store.prepare(updated, folderID: nil, to: f.destination, mounts: [])
            let restored = try store.reconciled(with: preview)
            guard let item = restored.items.first else { throw PublicationPolicy.unavailable }
            return item
        }
        #expect(try recover() == old)
        _ = try LibraryStore.publish(plan)
        let restored = try recover()
        #expect(!restored.pending && restored.version == new)
        let duplicate = try JSONEncoder().encode(Archive(items: [pending, old]))
        try duplicate.write(to: f.file, options: .atomic)
        #expect(throws: Problem.self) { try PublicationStore.load(home: f.home) }
        #expect(try Data(contentsOf: f.file) == duplicate)
    }

    @Test func failedPublishRestoresBindingAndNeverFollowsLocalLinks() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let result = try f.first()
        let plan = try result.store.prepare(f.library, folderID: nil, to: f.destination, mounts: [])
        _ = try LibraryStore.organize(.renameLibrary("另一个窗口"), in: f.library)
        #expect(throws: Problem.self) { try result.store.commit(plan, mounts: []) }
        #expect(try PublicationStore.load(home: f.home).items == result.store.items)
        #expect(try LibraryStore.load(at: f.destination).revision == result.library.revision)
        let other = f.root.appending(path: "其他文件")
        try FileManager.default.moveItem(at: f.file, to: other)
        let original = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: other)
        #expect(throws: Problem.self) { try PublicationStore.load(home: f.home) }
        #expect(try Data(contentsOf: other) == original)
    }
}
