import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct FolderSyncTests {
    private let manager = FileManager.default

    private struct Setup {
        let folder: URL
        let home: URL
        let library: Library
        let target: FolderSync.Target
        var store: FolderSyncStore { .init(target: target, home: home) }

        func scan(_ prior: FolderSync.Record? = nil, in current: Library? = nil) throws -> FolderSync.Preview {
            try FolderSync.scan(target, library: current ?? library, prior: prior, chosen: prior == nil ? folder : nil,
                                excluding: [home])
        }

        func pending(_ preview: FolderSync.Preview, ids: Set<String>? = nil) throws -> FolderSync.Pending {
            try preview.prepare(ids ?? Set(preview.changes.map(\.id)), excluding: [home, library.root])
        }
    }

    private func fixture(_ run: (Setup) throws -> Void) throws {
        let test = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = test.appending(path: "部门资料", directoryHint: .isDirectory)
        let home = test.appending(path: "本机", directoryHint: .isDirectory)
        try manager.createDirectory(at: test, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: test) }
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        let base = try LibraryStore.create(at: home.appending(path: "资料库"), name: "资料库")
        let destination = LibraryFolder(name: "交接")
        let library = try LibraryStore.organize(.create(destination), in: base)
        try run(.init(folder: folder, home: home, library: library, target: .init(libraryID: library.id, folderID: destination.id)))
    }

    private func write(_ content: String, to file: URL) throws {
        try Data(content.utf8).write(to: file, options: .atomic)
    }

    @Test func nestedSelectionAndChangesRoundTripWithoutReplacingExistingContent() throws {
        try fixture { test in
            let child = test.folder.appending(path: "备忘", directoryHint: .isDirectory)
            try manager.createDirectory(at: child, withIntermediateDirectories: false)
            let a = child.appending(path: "周会.md"), b = test.folder.appending(path: "随记.txt")
            try write("第一周", to: a)
            try write("记录", to: b)
            let first = try test.scan()
            #expect(first.changes.count == 2)
            #expect(first.changes.allSatisfy { $0.kind == .added })
            #expect(try test.store.load() == nil)
            let one = try test.pending(first, ids: ["备忘/周会.md"])
            #expect(one.files.count == 1)
            #expect(one.files.first?.folders == ["备忘"])
            let library = try LibraryStore.importFiles(one.files, into: test.library, folderID: test.target.folderID)
            #expect(library.folders.count == 2)
            #expect(library.folderPath(library.documents.first?.folderID) == "交接 / 备忘")
            try test.store.replace(nil, with: one.record)
            let prior = try #require(try test.store.load())
            let second = try test.scan(prior, in: library)
            #expect(second.changes.map(\.id) == ["随记.txt"])
            try write("第二周", to: a)
            let third = try test.scan(prior, in: library)
            #expect(third.changes.first(where: { $0.id == "备忘/周会.md" })?.kind == .modified)
            let all = try test.pending(third)
            let updated = try LibraryStore.importFiles(all.files, into: library, folderID: test.target.folderID)
            try test.store.replace(prior, with: all.record)
            #expect(updated.documents.count == 3)
            #expect(updated.documents.contains(library.documents[0]))
            #expect(try String(contentsOf: a, encoding: .utf8) == "第二周")
            #expect(try test.scan(test.store.load(), in: updated).changes.isEmpty)

            try manager.removeItem(at: child)
            let deletion = try test.scan(all.record, in: updated)
            #expect(deletion.changes.map(\.kind) == [.removed])
            let ack = try test.pending(deletion)
            #expect(ack.files.isEmpty)
            try test.store.replace(all.record, with: ack.record)
            #expect(try test.scan(test.store.load(), in: updated).changes.isEmpty)
            #expect(try LibraryStore.load(at: updated.root).documents == updated.documents)
            try test.store.replace(ack.record, with: nil)
            #expect(try test.store.load() == nil)
            #expect(try String(contentsOf: b, encoding: .utf8) == "记录")
        }
    }

    @Test func staleReviewRejectedBeforeAndDuringBatchCommit() throws {
        try fixture { test in
            let file = test.folder.appending(path: "资料.md")
            try write("甲", to: file)
            let review = try test.scan()
            #expect(throws: Problem.self) { try test.pending(review, ids: ["范围之外"]) }
            let prepared = try test.pending(review)
            try write("乙", to: file)
            #expect(throws: Problem.self) { try test.pending(review) }
            #expect(throws: Problem.self) { try LibraryStore.importFiles(prepared.files, into: test.library) }
            #expect(try LibraryStore.load(at: test.library.root).revision == test.library.revision)
            try manager.removeItem(at: file)
            let deletion = try test.scan(prepared.record)
            try write("新文件", to: file)
            #expect(throws: Problem.self) { try test.pending(deletion) }
        }
    }

    @Test func unreadableOrReplacedSourceNeverBecomesDeletion() throws {
        try fixture { test in
            let file = test.folder.appending(path: "记录.txt")
            try write("内容", to: file)
            let prior = try test.pending(test.scan()).record
            try write("", to: file)
            let invalid = try test.scan(prior)
            #expect(invalid.summary.skips[.invalid] == 1)
            #expect(invalid.changes.isEmpty)
            try manager.removeItem(at: file)
            try manager.createSymbolicLink(at: file, withDestinationURL: test.home)
            let skipped = try test.scan(prior)
            #expect(skipped.summary.skips[.linked] == 1)
            #expect(skipped.changes.isEmpty)
            let elsewhere = test.folder.deletingLastPathComponent().appending(path: "其他")
            try manager.moveItem(at: test.folder, to: elsewhere)
            #expect(throws: Problem.self) { try test.scan(prior) }
            try manager.createDirectory(at: test.folder, withIntermediateDirectories: false)
            #expect(throws: Problem.self) { try test.scan(prior) }
        }
    }

    @Test func rejectSharedRootsSymlinksAndStaleDestinations() throws {
        try fixture { test in
            let symlink = test.folder.deletingLastPathComponent().appending(path: "别名")
            try manager.createSymbolicLink(at: symlink, withDestinationURL: test.folder)
            let inputs = [test.home, test.library.root, test.folder.deletingLastPathComponent(), symlink, URL(fileURLWithPath: "/")]
            for input in inputs {
                #expect(throws: (any Error).self) {
                    try FolderSync.scan(test.target, library: test.library, prior: nil, chosen: input, excluding: [test.home])
                }
            }
            #expect(throws: Problem.self) {
                try FolderSync.Target(libraryID: test.library.id, folderID: UUID()).check(test.library)
            }
            try write("不参与同步", to: test.folder.appending(path: Policy.manifest))
            #expect(throws: Problem.self) { try test.scan() }
        }
    }

    @Test func privateAssociationIsScopedCheckedAndNeverOverwritesAChangedBaseline() throws {
        try fixture { test in
            let record = try test.pending(test.scan()).record
            let root = FolderSync.Target(libraryID: test.library.id, folderID: nil)
            try root.check(test.library)
            try test.store.replace(nil, with: record)
            let file = test.home.appending(path: FolderSync.Settings.directory).appending(path: test.target.filename)
            let flags = try manager.attributesOfItem(atPath: file.path)
            #expect(flags[.posixPermissions] as? Int == Desktop.privateFileMode)
            #expect(throws: Problem.self) { try test.store.replace(nil, with: record) }
            #expect(try FolderSyncStore(target: root, home: test.home).load() == nil)
            var malformed = record
            malformed.digests["../越界.md"] = String(repeating: "f", count: FolderSync.Settings.digestLength)
            #expect(throws: Problem.self) { try test.store.replace(record, with: malformed) }
            malformed.digests = ["文件.txt": "invalid"]
            #expect(throws: Problem.self) { try test.store.replace(record, with: malformed) }
            #expect(try test.store.load() == record)
            try write("无效记录", to: file)
            #expect(throws: Problem.self) { try test.store.load() }
            #expect(throws: Problem.self) { try test.store.replace(record, with: nil) }
            #expect(try String(contentsOf: file, encoding: .utf8) == "无效记录")
            try manager.removeItem(at: file)
            let original = test.library.root.appending(path: Policy.manifest)
            try manager.createSymbolicLink(at: file, withDestinationURL: original)
            #expect(throws: Problem.self) { try test.store.load() }
            #expect(try LibraryStore.load(at: test.library.root).id == test.library.id)
        }
    }
}
