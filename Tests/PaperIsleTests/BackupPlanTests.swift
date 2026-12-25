import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct BackupPlanTests {
    private let fs = FileManager.default

    private func isolated(_ work: (URL, Shelf) throws -> Void) throws {
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let initial = try LibraryStore.create(at: home.appending(path: "工作库"), name: "手册")
        let doc = Document(title: "问题", body: "正文")
        let library = try LibraryStore.save(doc, in: initial)
        try work(home, Shelf(library: library, mode: .local))
    }

    private func create(_ shelf: Shelf, at home: URL) throws -> BackupPlan {
        let input = BackupSource(.create, selected: shelf.id, archive: nil, shelves: [shelf])
        return try BackupPlan(BackupPreview(input, shelves: [shelf]), parent: nil, home: home)
    }

    @Test func completeFlowComparesLoadedChangesAndKeepsVersionsSeparate() throws {
        try isolated { home, shelf in
            #expect(try BackupLocal.recent(at: home).isEmpty)
            let plan = try create(shelf, at: home)
            #expect(!fs.fileExists(atPath: plan.destination.url.path))
            #expect(plan.destination.requiredBytes > plan.preview.usage.contentBytes)
            let result = try plan.commit(shelves: [shelf])
            #expect(try BackupLocal.recent(at: home) == [result.url])
            #expect(throws: Error.self) { try plan.commit(shelves: [shelf]) }
            var doc = try #require(shelf.library.documents.first)
            doc.body += "更新"
            let next = try LibraryStore.save(doc, in: shelf.library)
            let mounted = [Shelf(library: next, mode: .editor)]
            let inspect = BackupSource(.restore, selected: shelf.id, archive: result.url, shelves: mounted)
            #expect(inspect.selected == nil)
            let preview = try BackupPreview(inspect, shelves: mounted)
            #expect(preview.comparison?.documentChanges == 1)
            #expect(preview.comparison?.folderChanges == 0)
            let restore = try BackupPlan(preview, parent: nil, home: home)
            #expect(throws: Error.self) { try restore.commit(shelves: [shelf]) }
            guard case let .restored(copy) = try restore.commit(shelves: mounted) else {
                Issue.record("未生成恢复结果")
                return
            }
            #expect(copy.id != next.id)
            #expect(copy.documents == shelf.library.documents)
            #expect(try LibraryStore.load(at: next.root).documents == next.documents)
            #expect(try BackupLocal.recent(at: home) == [result.url])
        }
    }

    @Test func recoveryDoesNotRequireTheOriginalOrAWritableDefaultDestination() throws {
        try isolated { home, shelf in
            let backup = try create(shelf, at: home).commit(shelves: [shelf])
            try fs.removeItem(at: shelf.library.root)
            let input = BackupSource(.restore, selected: nil, archive: backup.url, shelves: [])
            let preview = try BackupPreview(input, shelves: [])
            #expect(preview.comparison == nil)
            let unsafe = home.appending(path: BackupAction.restore.container)
            try fs.createSymbolicLink(at: unsafe, withDestinationURL: home)
            #expect(throws: Error.self) { try BackupPlan(preview, parent: nil, home: home) }
            #expect(throws: Error.self) { try BackupPlan(preview, parent: backup.url, home: home) }
            let plan = try BackupPlan(preview, parent: home, home: home)
            let result = try plan.commit(shelves: [])
            let restored = try LibraryStore.load(at: result.url)
            #expect(restored.id != shelf.id)
            #expect(restored.documents == shelf.library.documents)
        }
    }

    @Test func inspectAndWriteRejectMissingDuplicateOrOutdatedInput() throws {
        try isolated { home, shelf in
            let missing = BackupSource(.create, selected: UUID(), archive: home, shelves: [shelf])
            #expect(missing.archive == nil)
            #expect(throws: Error.self) { try BackupPreview(missing, shelves: [shelf]) }
            let absent = BackupSource(.restore, selected: nil, archive: nil, shelves: [])
            #expect(throws: Error.self) { try BackupPreview(absent, shelves: []) }
            let duplicate = BackupSource(.create, selected: shelf.id, archive: nil, shelves: [shelf, shelf])
            #expect(throws: Error.self) { try BackupPreview(duplicate, shelves: [shelf, shelf]) }
            let plan = try create(shelf, at: home)
            let changed = Shelf(library: shelf.library, mode: .readOnly)
            #expect(throws: Error.self) { try plan.commit(shelves: [changed]) }
            #expect(throws: Error.self) { try plan.commit(shelves: []) }
            #expect(throws: Error.self) { try BackupPlan(plan.preview, parent: shelf.library.root, home: home) }
            _ = try LibraryStore.save(.init(title: "新文档", body: "内容"), in: shelf.library)
            #expect(throws: Error.self) { try plan.commit(shelves: [shelf]) }
            #expect(throws: Error.self) { try create(shelf, at: home) }
            #expect(!fs.fileExists(atPath: plan.destination.url.path))
        }
    }

    @Test func aManifestRewrittenWithTheSameRevisionInvalidatesThePreview() throws {
        try isolated { home, shelf in
            let plan = try create(shelf, at: home)
            let index = shelf.library.root.appending(path: Policy.manifest)
            let data = try Data(contentsOf: index)
            try (data + Data([0x20])).write(to: index, options: .atomic)
            let reread = try LibraryStore.load(at: shelf.library.root)
            #expect(reread.revision == shelf.library.revision)
            #expect(reread.documents == shelf.library.documents)
            #expect(throws: Error.self) { try plan.commit(shelves: [shelf]) }
            #expect(!fs.fileExists(atPath: plan.destination.url.path))
            let fresh = try create(shelf, at: home)
            #expect(fresh.preview.sourceDigest != plan.preview.sourceDigest)
            _ = try fresh.commit(shelves: [shelf])
        }
    }

    @Test func localMenuIgnoresStrayFilesLinksAndOtherFolders() throws {
        try isolated { home, shelf in
            let parent = try BackupLocal.folder(.create, at: home)
            let prefix = BackupAction.create.prefix
            let latest = parent.appending(path: prefix + "20261213", directoryHint: .isDirectory)
            let previous = parent.appending(path: prefix + "20261212", directoryHint: .isDirectory)
            for url in [previous, latest, parent.appending(path: "其他")] {
                try fs.createDirectory(at: url, withIntermediateDirectories: false)
            }
            try Data().write(to: parent.appending(path: prefix + "文件"))
            try fs.createSymbolicLink(at: parent.appending(path: prefix + "链接"), withDestinationURL: latest)
            #expect(try BackupLocal.recent(at: home) == [latest, previous])
            let source = BackupSource(.restore, selected: nil, archive: latest, shelves: [shelf])
            #expect(throws: Error.self) { try BackupPreview(source, shelves: [shelf]) }
            try fs.removeItem(at: parent)
            try fs.createSymbolicLink(at: parent, withDestinationURL: home)
            #expect(throws: Error.self) { try BackupLocal.recent(at: home) }
            #expect(throws: Error.self) { try create(shelf, at: home) }
        }
    }

    @Test func sameNamedLibrariesAndNonPathTitlesGetIndependentFolders() throws {
        try isolated { home, shelf in
            let library = Library(id: UUID(), name: String(repeating: "../%/a:\n资料", count: 80),
                                  revision: UUID(), root: home, documents: [])
            let date = Date()
            let first = BackupAction.create.filename(for: library, at: date)
            let second = BackupAction.create.filename(for: library, at: date)
            #expect(first != second)
            #expect(!first.contains("/"))
            #expect(!first.contains("."))
            #expect(first.utf8.count < Int(NAME_MAX))
            #expect(first.hasPrefix(BackupAction.create.prefix))
            let readonly = Shelf(library: shelf.library, mode: .readOnly)
            let firstBackup = try create(readonly, at: home).commit(shelves: [readonly])
            let next = try create(readonly, at: home).commit(shelves: [readonly])
            #expect(firstBackup.url != next.url)
            #expect(try BackupLocal.recent(at: home).count == 2)
        }
    }
}
