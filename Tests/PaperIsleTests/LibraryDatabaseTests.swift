import Foundation
import Darwin
import SQLite3
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct LibraryDatabaseTests {
    private func fixture(_ body: (URL, Shelf) async throws -> Void) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let folder = LibraryFolder(name: "仅目录名")
        let source = Source(name: "接口清单.txt", digest: "hash", segments: [
            Segment(locator: "第 1 行", text: "发布回滚流程"),
            Segment(locator: "第 2 行", text: "认证问题")
        ])
        let topic = Document(title: "项目记录", body: "R&D 和 Café；A\"BC • 100%_ok", sources: [source],
                             folderID: folder.id, tags: ["应急值班"], attributes: ["负责人": "李小明"])
        let copy = try LibraryStore.create(at: root.appending(path: "只读来源"), name: "目录")
        let shelf = Shelf(library: Library(id: copy.id, name: copy.name, revision: copy.revision, root: copy.root,
                                           documents: [topic, Document(title: "排期", body: "ALPHA")], folders: [folder]),
                          mode: .readOnly)
        try await body(root.appending(path: "index.sqlite"), shelf)
    }

    private func sql(_ url: URL, _ statement: String) throws -> Int {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw Problem("测试数据库不可用") }
        var row: OpaquePointer?
        defer { sqlite3_finalize(row) }
        guard sqlite3_prepare_v2(db, statement, -1, &row, nil) == SQLITE_OK else { throw Problem("测试 SQL 无效") }
        let status = sqlite3_step(row)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { throw Problem("测试 SQL 失败") }
        return status == SQLITE_ROW ? Int(sqlite3_column_int(row, 0)) : 0
    }

    @Test func literalFTSAndShortSearchFollowOriginalMatcher() async throws {
        try await fixture { file, shelf in
            let index = LibraryDatabase(url: file)
            try await index.sync([shelf])
            let metadata = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(metadata[.posixPermissions] as? Int == 0o600)
            #expect(try sql(file, "SELECT count(*) FROM lookup WHERE lookup MATCH '滚流程'") == 1)
            for term in ["项目记", "项目", "记", "清单.txt", "回滚流程", "100%_", "a\"bc", "Café", "cafe\u{301}", "cafe",
                         "负责人", "李小明", "应急值", "程认证", "仅目录名", "alPhA", " OR ", "*", "NEAR(a b)", "'", "", "  清单 "] {
                let expected = Set(shelf.library.documents.filter { $0.matches(term) }.map { EntryKey(library: shelf.id, document: $0.id) })
                let matches = try await index.matching(term, in: [shelf])
                #expect(matches == expected)
            }
            for invalid in ["项目\n记录", String(repeating: "字", count: Policy.maxQuery + 1)] {
                let matches = try await index.matching(invalid, in: [shelf])
                #expect(matches.isEmpty)
            }
        }
    }

    @Test func persistenceSameRevisionRefreshAndUnmount() async throws {
        try await fixture { file, shelf in
            let first = shelf.library
            var changed = try #require(first.documents.first)
            let second = Shelf(library: Library(id: UUID(), name: "副本", revision: first.revision,
                                                root: first.root, documents: [changed], folders: first.folders), mode: .readOnly)
            let db = LibraryDatabase(url: file)
            try await db.sync([shelf, second])
            let original = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
            let restarted = LibraryDatabase(url: file)
            let results = try await restarted.matching("发布回滚", in: [shelf, second])
            #expect(results.count == 2)
            let current = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
            #expect(original != nil && original == current)
            let source = try #require(changed.sources.first)
            changed.sources = [Source(id: source.id, name: source.name, digest: source.digest,
                                      segments: [.init(locator: "第 1 行", text: "重新提取段落")])]
            let update = Shelf(library: Library(id: second.id, name: "副本", revision: first.revision,
                                                root: first.root, documents: [changed], folders: first.folders), mode: .readOnly)
            let new = try await restarted.matching("重新提取", in: [shelf, update])
            #expect(new == [EntryKey(library: second.id, document: changed.id)])
            let old = try await restarted.matching("发布回滚", in: [shelf, update])
            #expect(old == [EntryKey(library: first.id, document: changed.id)])
            try await restarted.sync([update])
            #expect(try sql(file, "SELECT count(*) FROM libraries") == 1)
            try await restarted.sync([])
            for table in ["libraries", "documents", "tags", "attributes", "folders", "sources", "lookup"] {
                #expect(try sql(file, "SELECT count(*) FROM \(table)") == 0)
            }
        }
    }

    @Test func editingOneDocumentKeepsUnchangedRowsAndDropsObsoleteTerms() async throws {
        try await fixture { file, shelf in
            let index = LibraryDatabase(url: file)
            try await index.sync([shelf])
            let records = shelf.library.documents
            let count = "SELECT rowid FROM documents WHERE title='排期'"
            let before = try sql(file, count)
            var edited = records[0]
            edited.body = "新修订的正文"
            edited.attributes = ["项目": "展览馆"]
            edited.tags = []
            edited.folderID = nil
            let next = Library(id: shelf.id, name: "新库名", revision: UUID(), root: shelf.library.root,
                               documents: [records[1], edited])
            let updated = Shelf(library: next, mode: shelf.mode)
            try await index.sync([updated])
            #expect(try sql(file, count) == before)
            #expect(try sql(file, "SELECT count(*) FROM folders") == 0)
            #expect(try sql(file, "SELECT count(*) FROM lookup") == records.count)
            #expect(try sql(file, "SELECT count(*) FROM tags") == 0)
            let project = try await index.matching("展览馆", in: [updated])
            #expect(project == [EntryKey(library: shelf.id, document: edited.id)])
            let unused = try await index.matching("李小明", in: [updated])
            #expect(unused.isEmpty)
            let restored = try await index.matching("应急值班", in: [shelf])
            #expect(restored == project)
        }
    }

    @Test func invalidOrOutdatedIndexIsRebuilt() async throws {
        try await fixture { url, shelf in
            let db = LibraryDatabase(url: url)
            try Data("失效索引".utf8).write(to: url)
            try await db.sync([shelf])
            for sqlText in ["PRAGMA user_version=0", "DELETE FROM lookup", "DROP TABLE documents"] {
                _ = try sql(url, sqlText)
                let matches = try await db.matching("应急值班", in: [shelf])
                #expect(matches.count == 1)
                #expect(try sql(url, "PRAGMA user_version") > 0)
            }
        }
    }

    @Test func refusesSharedRootsLinksAndDuplicateIDs() async throws {
        try await fixture { url, shelf in
            let fs = FileManager.default
            let directory = shelf.library.root
            let nested = directory.appending(path: "index.sqlite")
            await #expect(throws: (any Error).self) { try await LibraryDatabase(url: nested).sync([shelf]) }
            #expect(!fs.fileExists(atPath: nested.path))
            let manifest = directory.appending(path: Policy.manifest)
            let original = try Data(contentsOf: manifest)
            try fs.createSymbolicLink(at: url, withDestinationURL: manifest)
            let db = LibraryDatabase(url: url)
            await #expect(throws: (any Error).self) { try await db.sync([shelf]) }
            try fs.removeItem(at: url)
            try fs.linkItem(at: manifest, to: url)
            await #expect(throws: (any Error).self) { try await db.sync([shelf]) }
            #expect(try Data(contentsOf: manifest) == original)
            await #expect(throws: Problem.self) { try await db.sync([shelf, shelf]) }
        }
    }

    @Test func anotherIndexOwnerDoesNotBlockMemorySearchOrLaterRecovery() async throws {
        try await fixture { file, shelf in
            let index = LibraryDatabase(url: file)
            try await index.sync([shelf])
            let lock = open(file.path + ".lock", O_RDWR | O_CLOEXEC)
            guard lock >= 0 else { throw Problem("无法打开索引锁。") }
            defer { close(lock) }
            try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
            let term = "发布回滚"
            await #expect(throws: (any Error).self) { try await index.matching(term, in: [shelf]) }
            let memory = Catalogue.entries(shelves: [shelf], state: LocalState(), scope: .all, query: term)
            #expect(memory.count == 1)
            try #require(flock(lock, LOCK_UN) == 0)
            let restored = try await index.matching(term, in: [shelf])
            #expect(restored == Set(memory.map(\.id)))
        }
    }

    @Test func localClippingLockAndPrivateIndexAreIndependent() async throws {
        try await fixture { file, shelf in
            let directory = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw Problem("无法打开测试目录") }
            defer { close(directory) }
            try #require(flock(directory, LOCK_EX | LOCK_NB) == 0)
            let index = LibraryDatabase(url: file)
            try await index.sync([shelf])
            let matches = try await index.matching("回滚", in: [shelf])
            #expect(matches.count == 1)
        }
    }
}
