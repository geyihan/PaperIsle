import Foundation
import Darwin
import Testing
import IsleCore
@testable import PaperIsle

struct DraftStoreTests {
    private struct Fixture {
        let folder = LibraryFolder(name: "项目")
        let id = UUID()
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let document: Document
        var file: URL { home.appending(path: DraftPolicy.file) }

        init() throws {
            let source = Source(name: "说明.txt", digest: String(repeating: "a", count: 64),
                                segments: [.init(locator: "第一行", text: "原件中的文本")])
            document = Document(title: "现有笔记", body: "修改前原文", sources: [source], folderID: folder.id,
                                tags: ["待验收"], attributes: ["作者":"小组", "版本":"初稿"],
                                references: ["附录":UUID()], position: 0)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        }

        func remove() { try? FileManager.default.removeItem(at: home) }

        func library(root: URL? = nil, docs: [Document]? = nil, folders: [LibraryFolder]? = nil) -> Library {
            Library(id: id, name: "本机测试", revision: UUID(),
                    root: root ?? home.appending(path: "私密目录", directoryHint: .isDirectory),
                    documents: docs ?? [document], folders: folders ?? [folder])
        }

        func draft(id: UUID = UUID(), original: Document? = nil, time: Date = Date(),
                   body: String = "草稿正文", pending: [String] = [], removed: [String] = []) throws -> DraftRecord {
            let original = original ?? document
            return try DraftRecord(id: id, library: library(docs: [original]), original: original, existing: true,
                                   folderID: folder.id, title: "", body: body, tags: "#项目，",
                                   attributes: [.init(name: "", value: ""), .init(name: "", value: "编写中")],
                                   fileNames: pending, removedNames: removed, updated: time)
        }
    }

    @Test func persistsIncompleteFieldsWithoutFilesOrSourceText() throws {
        let f = try Fixture()
        defer { f.remove() }
        let original = try DraftStore.load(home: f.home)
        #expect(original.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.file.path))
        let draft = try f.draft(body: "第一行\n第二行\t", pending: ["读我.md"], removed: ["说明.txt"])
        let saved = try original.saving(draft)
        let bytes = try Data(contentsOf: f.file)
        let raw = String(decoding: bytes, as: UTF8.self)
        #expect(raw.contains("读我.md") && raw.contains("说明.txt"))
        #expect(!raw.contains("私密目录") && !raw.contains(f.home.lastPathComponent))
        #expect(!raw.contains("修改前原文") && !raw.contains("原件中的文本"))
        let attributes = try FileManager.default.attributesOfItem(atPath: f.file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == Desktop.privateFileMode)
        #expect(saved.items == [draft])
        #expect(try DraftStore.load(home: f.home).items == [draft])
        #expect(draft.matches(f.library()))
        let empty = try saved.removing(draft.id)
        #expect(empty.items.isEmpty)
        #expect(try DraftStore.load(home: f.home).items.isEmpty)
        #expect(throws: Problem.self) { try empty.removing(draft.id) }
    }

    @Test func documentFingerprintScopesConflictsToTheActualSource() throws {
        let f = try Fixture()
        defer { f.remove() }
        let draft = try f.draft()
        var renamed = f.folder
        renamed.name = "同一目录已改名"
        let unrelated = Document(title: "其他", body: "无关更新")
        #expect(draft.matches(f.library(docs: [unrelated, f.document], folders: [renamed])))
        #expect(!draft.matches(f.library(root: f.home.appending(path: "其他副本"))))
        #expect(!draft.matches(f.library(docs: [])))
        #expect(!draft.matches(f.library(folders: [])))
        let other = Library(id: UUID(), name: "另一个库", revision: UUID(), root: f.library().root,
                            documents: [f.document], folders: [f.folder])
        #expect(!draft.matches(other))
        var versions: [IsleCore.Document] = []
        var doc = f.document
        doc.title += "新"
        versions.append(doc)
        doc = f.document
        doc.body += "修订"
        versions.append(doc)
        doc = f.document
        doc.folderID = nil
        versions.append(doc)
        doc = f.document
        doc.tags.append("新")
        versions.append(doc)
        doc = f.document
        doc.attributes["状态"] = "变更"
        versions.append(doc)
        doc = f.document
        doc.references["附录"] = UUID()
        versions.append(doc)
        doc = f.document
        doc.position = 1
        versions.append(doc)
        doc = f.document
        doc.modified.addTimeInterval(1)
        versions.append(doc)
        doc = f.document
        doc.sources = [.init(id: doc.sources[0].id, name: doc.sources[0].name,
                             digest: String(repeating: "b", count: 64), segments: [])]
        versions.append(doc)
        for changed in versions { #expect(!draft.matches(f.library(docs: [changed]))) }
    }

    @Test func newNoteCannotOverwriteAnExistingDocumentOrLoseTarget() throws {
        let f = try Fixture()
        defer { f.remove() }
        let blank = Document(title: "", body: "")
        let draft = try DraftRecord(id: UUID(), library: f.library(), original: blank, existing: false,
                                    folderID: f.folder.id, title: "", body: "", tags: "", attributes: [],
                                    fileNames: ["附件.txt"], removedNames: [])
        #expect(draft.matches(f.library()))
        #expect(!draft.matches(f.library(docs: [blank])))
        #expect(!draft.matches(f.library(folders: [])))
        #expect(throws: Problem.self) {
            try DraftRecord(id: UUID(), library: f.library(), original: f.document, existing: false,
                            folderID: nil, title: "", body: "", tags: "",
                            attributes: [], fileNames: [], removedNames: [])
        }
    }

    @Test func rejectsStaleEditsWithinOrAcrossSnapshotsWithoutEvictingOthers() throws {
        let f = try Fixture()
        defer { f.remove() }
        let first = try f.draft()
        let other = try f.draft()
        let current = try DraftStore.load(home: f.home).saving(first).saving(other)
        let later = first.updated.addingTimeInterval(1)
        let revision = try f.draft(id: first.id, time: later, body: "新内容")
        let fresh = try current.saving(revision)
        #expect(fresh.items == [revision, other])
        #expect(throws: Problem.self) { try current.removing(first.id) }
        #expect(throws: Problem.self) { try current.saving(other) }
        #expect(throws: Problem.self) { try fresh.saving(first) }
        var doc = f.document
        doc.tags.removeAll()
        let wrongBase = try f.draft(id: first.id, original: doc, time: later.addingTimeInterval(1))
        #expect(throws: Problem.self) { try fresh.saving(wrongBase) }
        #expect(try DraftStore.load(home: f.home).items == fresh.items)
    }

    @Test func invalidInputAndCorruptFilesFailClosed() throws {
        let f = try Fixture()
        defer { f.remove() }
        for name in ["/tmp/file.md", "../秘密.txt", "C:\\秘密.txt", "带\n换行.txt", "脚本.command", ""] {
            #expect(throws: Problem.self) { try f.draft(pending: [name]) }
        }
        #expect(throws: Problem.self) { try f.draft(removed: ["其他.txt"]) }
        #expect(throws: Problem.self) { try f.draft(removed: ["说明.txt","说明.txt"]) }
        #expect(throws: Problem.self) { try f.draft(pending: Array(repeating: "资料.md", count: Policy.maxFiles + 1)) }
        #expect(throws: Problem.self) { try f.draft(body: String(repeating: "甲", count: Policy.maxNote + 1)) }
        #expect(throws: Problem.self) { try f.draft(body: "含\0控制字符") }
        #expect(throws: Problem.self) { try f.draft(time: .distantFuture) }
        let store = try DraftStore.load(home: f.home)
        let item = try f.draft()
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        func malformed(_ field: String, _ value: Any) -> [String: Any] {
            var row = json
            row[field] = value
            return row
        }
        let invalid = [malformed("location", "AA=="), malformed("originalDigest", NSNull()),
                       malformed("fileNames", ["/etc/file.txt"]), malformed("existing", false),
                       malformed("tags", String(repeating: "a", count: LibraryTags.maxInputBytes + 1)),
                       malformed("title", String(repeating: "a", count: Policy.maxName + 1))]
        var batches = invalid.map { [$0] }
        batches.append([json,json])
        batches.append(Array(repeating: json, count: DraftPolicy.maxItems + 1))
        let archives = try batches.map { try JSONSerialization.data(withJSONObject: ["schema":DraftPolicy.schema, "items":$0]) }
        let wrongVersion = try JSONSerialization.data(withJSONObject: ["schema":DraftPolicy.schema + 1, "items":[]])
        for data in archives + [wrongVersion, Data(), Data("invalid".utf8), Data(count: DraftPolicy.maxBytes + 1)] {
            try data.write(to: f.file)
            #expect(throws: Problem.self) { try DraftStore.load(home: f.home) }
            #expect(throws: Problem.self) { try store.saving(item) }
            #expect(try Data(contentsOf: f.file) == data)
        }
    }

    @Test func fullStoreRetainsEveryDraftAndRejectsLinks() throws {
        let f = try Fixture()
        defer { f.remove() }
        let records = try (0..<DraftPolicy.maxItems).map { try f.draft(body: "草稿\($0)") }
        struct Archive: Encodable { let schema: Int; let items: [DraftRecord] }
        let bytes = try JSONEncoder().encode(Archive(schema: DraftPolicy.schema, items: records))
        try bytes.write(to: f.file)
        let full = try DraftStore.load(home: f.home)
        let extra = try f.draft()
        #expect(throws: Problem.self) { try full.saving(extra) }
        #expect(try Data(contentsOf: f.file) == bytes)
        let external = f.home.appending(path: "不可覆盖")
        try FileManager.default.moveItem(at: f.file, to: external)
        try FileManager.default.createSymbolicLink(at: f.file, withDestinationURL: external)
        #expect(throws: Problem.self) { try DraftStore.load(home: f.home) }
        #expect(throws: Problem.self) { try full.removing(records[0].id) }
        #expect(try Data(contentsOf: external) == bytes)
    }
}
