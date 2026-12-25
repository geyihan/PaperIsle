import Foundation
import Darwin
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct DocumentHistoryTests {
    private let fs = FileManager.default

    private enum RejectedWrite: Error, Equatable { case conflict }
    private enum RejectingWriter: DocumentWriting {
        static func save(_ document: Document, in library: Library, importing files: [URL],
                         removing removedIDs: Set<UUID>, links: WikiLinks.Resolution,
                         images: [NoteImage], imagePolicy: ImageMovePolicy) throws -> Library {
            throw RejectedWrite.conflict
        }
    }

    private enum FailedReadback: DocumentWriting {
        static func save(_ document: Document, in library: Library, importing files: [URL],
                         removing removedIDs: Set<UUID>, links: WikiLinks.Resolution,
                         images: [NoteImage], imagePolicy: ImageMovePolicy) throws -> Library {
            _ = try LibraryStore.save(document, in: library, importing: files, removing: removedIDs,
                                      links: links, images: images, imagePolicy: imagePolicy)
            throw RejectedWrite.conflict
        }
    }

    @Test func nativeCheckpointSurvivesWhenWriteSucceededButReadbackFailed() throws {
        try fixture { home, _ in
            let book = try LibraryStore.createMarkdown(at: home.appending(path: "原生库", directoryHint: .isDirectory), name: "原生库")
            let initial = Document(title: "练习", body: "第一稿")
            let current = try LibraryStore.save(initial, in: book)
            let key = EntryKey(library: current.id, document: initial.id)
            var edit = try #require(current.documents.first)
            edit.body = "第二稿"
            #expect(throws: RejectedWrite.conflict) {
                try DocumentHistory.save(edit, in: current, at: home, writer: RejectingWriter.self)
            }
            #expect(try DocumentHistory.list(key, at: home).records.isEmpty)
            #expect(throws: RejectedWrite.conflict) {
                try DocumentHistory.save(edit, in: current, at: home, writer: FailedReadback.self)
            }
            let record = try #require(try DocumentHistory.list(key, at: home).records.first)
            #expect(try DocumentHistory.preview(record, for: key, at: home).body == initial.body)
            #expect(try LibraryStore.load(at: book.root).documents.first?.body == edit.body)
        }
    }

    @Test func rejectedCommitRetiresOnlyItsPendingCheckpoint() throws {
        try fixture { home, book in
            var edit = Document(title: "示例", body: "第一稿")
            let first = try DocumentHistory.save(edit, in: book, at: home)
            edit.body = "第二稿"
            let current = try DocumentHistory.save(edit, in: first, at: home)
            let key = EntryKey(library: current.id, document: edit.id)
            let before = try DocumentHistory.list(key, at: home).records
            #expect(before.count == 1)
            edit.body = "写入失败"
            #expect(throws: RejectedWrite.conflict) {
                try DocumentHistory.save(edit, in: current, at: home, writer: RejectingWriter.self)
            }
            #expect(try LibraryStore.load(at: book.root).revision == current.revision)
            #expect(try DocumentHistory.list(key, at: home).records.map(\.id) == before.map(\.id))
        }
    }

    private func fixture(_ run: (URL, Library) throws -> Void) throws {
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let library = try LibraryStore.create(at: home.appending(path: "工作库"), name: "部门")
        try run(home, library)
    }

    private func root(_ key: EntryKey, at home: URL) -> URL {
        home.appending(path: DocumentHistory.PolicyValues.directory, directoryHint: .isDirectory)
            .appending(path: key.library.uuidString, directoryHint: .isDirectory)
            .appending(path: key.document.uuidString, directoryHint: .isDirectory)
    }

    @Test func restoreRecreatesRemovedOriginalWhileKeepingCurrentLocationAndRanking() throws {
        try fixture { home, initial in
            let folder = LibraryFolder(name: "归档")
            var library = try LibraryStore.organize(.create(folder), in: initial)
            let target = Document(title: "手册", body: "要点")
            library = try LibraryStore.save(target, in: library)
            let previous = Document(title: "前稿", body: "[[手册]]\n已评审", tags: ["旧标签"], attributes: ["作者": "一组"])
            let key = EntryKey(library: library.id, document: previous.id)
            let file = home.appending(path: "原始资料.txt")
            let contents = Data("原件内容".utf8)
            try contents.write(to: file)
            library = try DocumentHistory.save(previous, in: library, importing: [file], at: home)
            try fs.removeItem(at: file)
            #expect(try DocumentHistory.list(key, at: home).records.isEmpty)
            let old = try #require(library.documents.first)
            let source = try #require(old.sources.first)
            let originalFile = try LibraryStore.sourceURL(source, in: library)
            var edit = old
            edit.title = "修订稿"
            edit.body = "新见解"
            edit.tags = ["新标签"]
            edit.attributes = ["作者": "二组"]
            library = try DocumentHistory.save(edit, in: library, removing: [source.id], at: home)
            #expect(!fs.fileExists(atPath: originalFile.path))
            let record = try #require(DocumentHistory.list(key, at: home).records.first)
            #expect(try DocumentHistory.preview(record, for: key, at: home) == old)
            library = try LibraryStore.organize(.moveDocuments([edit.id], folder.id), in: library)
            library = try LibraryStore.organize(.orderDocuments(folder.id, [edit.id]), in: library)
            let before = library.revision
            library = try DocumentHistory.restore(record, in: library, at: home)
            #expect(library.revision != before)
            let restored = try #require(LibraryStore.load(at: library.root).documents.first)
            #expect(restored.title == old.title && restored.body == old.body)
            #expect(restored.id == old.id && restored.sources == old.sources)
            #expect(restored.tags == old.tags && restored.attributes == old.attributes)
            #expect(restored.references == ["手册": target.id])
            #expect(restored.position == 0 && restored.folderID == folder.id)
            #expect(try Data(contentsOf: LibraryStore.sourceURL(source, in: library)) == contents)
            let rollback = try DocumentHistory.list(key, at: home)
            #expect(rollback.records.count == 2)
            let next = try #require(rollback.records.first { $0.id != record.id })
            library = try DocumentHistory.restore(next, in: library, at: home)
            #expect(library.documents.first?.body == edit.body)
            #expect(library.documents.first?.sources.isEmpty == true)
            #expect(library.documents.first?.folderID == folder.id)
        }
    }

    @Test func noOpsFailuresAndStaleWritesDoNotGenerateHistory() throws {
        try fixture { home, initial in
            let doc = Document(title: "文档", body: "原始")
            let key = EntryKey(library: initial.id, document: doc.id)
            let library = try DocumentHistory.save(doc, in: initial, at: home)
            let unchanged = try DocumentHistory.save(doc, in: library, at: home)
            #expect(library.revision == unchanged.revision)
            var invalid = doc
            invalid.body = ""
            #expect(throws: Problem.self) { try DocumentHistory.save(invalid, in: library, at: home) }
            #expect(throws: Problem.self) { try DocumentHistory.save(doc, in: library, removing: [UUID()], at: home) }
            let records = try DocumentHistory.list(key, at: home)
            #expect(records.rejected == 0 && records.records.isEmpty)
            var changed = doc
            changed.attributes = ["状态": "已发布"]
            let updated = try DocumentHistory.save(changed, in: library, at: home)
            #expect(throws: Problem.self) { try DocumentHistory.save(doc, in: library, at: home) }
            let snapshots = try DocumentHistory.list(key, at: home)
            #expect(snapshots.records.count == 1)
            let prior = try #require(snapshots.records.first)
            #expect(throws: Problem.self) { try DocumentHistory.restore(prior, in: library, at: home) }
            #expect(try LibraryStore.load(at: library.root).revision == updated.revision)
            #expect(try DocumentHistory.list(key, at: home).records.count == 1)
            let metadata = root(key, at: home).appending(path: prior.id.uuidString)
                .appending(path: DocumentHistory.PolicyValues.record)
            #expect(try fs.attributesOfItem(atPath: metadata.path)[.posixPermissions] as? Int == Desktop.privateFileMode)
        }
    }

    @Test func copiesWithIdenticalDocumentIDsDoNotInheritPrivateHistory() throws {
        try fixture { home, initial in
            var doc = Document(title: "旧标题", body: "内部草稿")
            let key = EntryKey(library: initial.id, document: doc.id)
            var library = try DocumentHistory.save(doc, in: initial, at: home)
            doc.body = "对外正文"
            library = try DocumentHistory.save(doc, in: library, at: home)
            let record = try #require(DocumentHistory.list(key, at: home).records.first)
            let export = try LibraryStore.export(library, to: home.appending(path: "公开"), including: [doc.id])
            let other = EntryKey(library: export.id, document: doc.id)
            #expect(try DocumentHistory.list(other, at: home).records.isEmpty)
            #expect(throws: Problem.self) { try DocumentHistory.preview(record, for: other, at: home) }
            #expect(throws: Problem.self) { try DocumentHistory.restore(record, in: export, at: home) }
            let exported = try fs.subpathsOfDirectory(atPath: export.root.path)
            #expect(!exported.contains(where: { $0.contains(DocumentHistory.PolicyValues.directory) }))
            #expect(try LibraryStore.load(at: export.root).documents.first?.body == doc.body)
        }
    }

    @Test func corruptMetadataAndChangedArchiveDoNotOverwriteLiveContent() throws {
        try fixture { home, initial in
            var doc = Document(title: "核对", body: "初版")
            let key = EntryKey(library: initial.id, document: doc.id)
            var library = try DocumentHistory.save(doc, in: initial, at: home)
            doc.body = "现行版"
            library = try DocumentHistory.save(doc, in: library, at: home)
            let record = try #require(DocumentHistory.list(key, at: home).records.first)
            let archive = root(key, at: home).appending(path: record.id.uuidString, directoryHint: .isDirectory)
            let archiveLibrary = try LibraryStore.load(at: archive)
            var changed = try #require(archiveLibrary.documents.first)
            changed.body = "被更改"
            _ = try LibraryStore.save(changed, in: archiveLibrary)
            #expect(throws: Problem.self) { try DocumentHistory.preview(record, for: key, at: home) }
            #expect(throws: Problem.self) { try DocumentHistory.restore(record, in: library, at: home) }
            let path = archive.appending(path: DocumentHistory.PolicyValues.record)
            let original = try Data(contentsOf: path)
            try Data(repeating: 0, count: DocumentHistory.PolicyValues.recordBytes + 1).write(to: path)
            let corrupt = try DocumentHistory.list(key, at: home)
            #expect(corrupt.rejected == 1 && corrupt.records.isEmpty)
            try original.write(to: path)
            #expect(try LibraryStore.load(at: library.root).documents.first?.body == "现行版")
        }
    }

    @Test func privateDirectoryRejectsLinksAndLockConflictBeforeLiveWrite() throws {
        try fixture { home, initial in
            var doc = Document(title: "锁测试", body: "初版")
            let key = EntryKey(library: initial.id, document: doc.id)
            let library = try DocumentHistory.save(doc, in: initial, at: home)
            doc.body = "新稿"
            let path = home.appending(path: DocumentHistory.PolicyValues.directory)
            try fs.createSymbolicLink(at: path, withDestinationURL: initial.root)
            #expect(throws: Problem.self) { try DocumentHistory.save(doc, in: library, at: home) }
            #expect(throws: Problem.self) { try DocumentHistory.list(key, at: home) }
            try fs.removeItem(at: path)
            _ = try DocumentHistory.save(try #require(library.documents.first), in: library, at: home)
            let fd = open(root(key, at: home).path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw Problem("无法打开历史目录。") }
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try DocumentHistory.save(doc, in: library, at: home) }
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            try #require(flock(fd, LOCK_UN) == 0)
            let updated = try DocumentHistory.save(doc, in: library, at: home)
            #expect(updated.documents.first?.body == doc.body)
        }
    }

    @Test func retentionPrunesOnlyOldVersionsAfterSuccessfulEdits() throws {
        try fixture { home, initial in
            var doc = Document(title: "持续更新", body: "0")
            let key = EntryKey(library: initial.id, document: doc.id)
            var library = try DocumentHistory.save(doc, in: initial, at: home)
            let count = DocumentHistory.PolicyValues.retained
            for index in 1...(count + 1) {
                doc.body = String(index)
                library = try DocumentHistory.save(doc, in: library, at: home)
            }
            let records = try DocumentHistory.list(key, at: home)
            #expect(records.records.count == count && records.rejected == 0)
            let oldest = try #require(records.records.last)
            let newest = try #require(records.records.first)
            #expect(try DocumentHistory.preview(oldest, for: key, at: home).body == "1")
            #expect(try DocumentHistory.preview(newest, for: key, at: home).body == String(count))
        }
    }

    @Test func comparisonPreservesRepeatedLinesUnicodeAndMetadataAndBoundsLargeEdits() throws {
        let old = Document(title: "旧稿", body: "一\n二\n二\n\n结尾", tags: ["旧"])
        var edit = old
        edit.title = "定稿"
        edit.body = "前言\n一\n二\n三\n\n结尾\n"
        edit.tags = ["新"]
        edit.attributes = ["负责人": "小李"]
        let result = HistoryComparison(previous: old, current: edit)
        #expect(result.fields.map(\.label) == ["标题", "标签", "属性 · 负责人"])
        #expect(result.lines.filter { $0.kind != .added }.map(\.content).joined(separator: "\n") == old.body)
        #expect(result.lines.filter { $0.kind != .removed }.map(\.content).joined(separator: "\n") == edit.body)
        #expect(!result.grouped)
        #expect(HistoryComparison(previous: old, current: old).identical)
        var original = old
        original.references = ["资料": try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))]
        var rebound = original
        rebound.references = ["资料": try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))]
        #expect(!HistoryComparison(previous: original, current: rebound).identical)
        let large = Document(title: "很多行", body: "开头\n" + String(repeating: "旧\n", count: 8_000) + "结尾")
        var newer = large
        newer.body = "开头\n" + String(repeating: "新\n", count: 8_000) + "结尾"
        let grouped = HistoryComparison(previous: large, current: newer)
        #expect(grouped.grouped && grouped.lines.count == 2)
        #expect(!grouped.lines.contains(where: { $0.content.contains("开头") || $0.content.contains("结尾") }))
    }
}
