import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct EnrichedDetailsTests {
    private func fixture(_ action: (URL, Library) throws -> Void) throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: parent) }
        let library = try LibraryStore.create(at: parent.appending(path: "工作库"), name: "项目资料")
        try action(parent, library)
    }

    private func bytes(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    private func manifest(_ library: Library) throws -> LibraryFormat.Manifest {
        try JSONDecoder().decode(LibraryFormat.Manifest.self, from: bytes(library))
    }

    @Test func attributeOnlyEditUpgradesAndPreservesMarkdownRevision() throws {
        try fixture { _, initial in
            let tagged = try LibraryStore.save(Document(title: "值班手册", body: "交接事项", tags: ["运行"]), in: initial)
            let before = try manifest(tagged)
            #expect(before.schema == Policy.organizationSchema)
            var note = try #require(tagged.documents.first)
            note.attributes = ["类型": "项目交付", "服务负责人": "维护小组", "工单号": "OPS-123"]
            let updated = try LibraryStore.save(note, in: tagged)
            let loaded = try LibraryStore.load(at: updated.root)
            let after = try manifest(loaded)
            let saved = try #require(loaded.documents.first)
            #expect(after.schema == Policy.enrichedSchema)
            #expect(after.documents.first?.version == before.documents.first?.version)
            #expect(after.documents.first?.digest == before.documents.first?.digest)
            #expect(saved.attributes == note.attributes && saved.tags == note.tags)
            #expect(saved.id == note.id && saved.modified == note.modified)
            #expect(saved.matches("服务负责人") && saved.matches("ops-123"))
            note.attributes = [:]
            let cleared = try LibraryStore.save(note, in: loaded)
            let index = try manifest(cleared)
            #expect(index.schema == Policy.enrichedSchema)
            #expect(index.documents.first?.attributes == nil)
            #expect(try LibraryStore.load(at: cleared.root).documents.first?.attributes.isEmpty == true)
        }
    }

    @Test func referencesBindOnlyUniqueProseAndSurviveTargetRename() throws {
        try fixture { _, initial in
            let target = Document(title: "原名", body: "目标")
            var library = initial
            for doc in [target, Document(title: "代码一", body: "正文"), Document(title: "代码二", body: "正文"),
                        Document(title: "代码三", body: "正文"), Document(title: "API", body: "第一篇"),
                        Document(title: "api", body: "第二篇")] {
                library = try LibraryStore.save(doc, in: library)
            }
            let note = Document(title: "关联页", body: """
                𠀀 \u{60}[[代码一]]\u{60} [[原名]] 与 [[原名]]
                ~~~swift
                [[代码二]]
                ~~~
                \u{60}\u{60}\u{60}
                [[代码三]]
                \u{60}\u{60}\u{60}
                [[Api]]、[[缺失]]、[[关联页]]
                """, references: ["原名": UUID(), "伪造": UUID()])
            library = try LibraryStore.save(note, in: library)
            library = try LibraryStore.load(at: library.root)
            #expect(try manifest(library).schema == Policy.enrichedSchema)
            let reference = try #require(library.documents.first { $0.id == note.id })
            #expect(reference.references == ["原名": target.id])
            var renamed = try #require(library.documents.first { $0.id == target.id })
            renamed.title = "改名后"
            library = try LibraryStore.save(renamed, in: library)
            library = try LibraryStore.save(Document(title: "原名", body: "替代文档"), in: library)
            var changed = reference
            changed.body += "\n\n再次引用 [[原名]] 与 [[改名后]]"
            library = try LibraryStore.save(changed, in: library)
            let loaded = try LibraryStore.load(at: library.root)
            let links = try #require(loaded.documents.first { $0.id == note.id }?.references)
            #expect(links == ["原名": target.id, "改名后": target.id])
            #expect(loaded.documents.first { $0.id == links["原名"] }?.title == renamed.title)
        }
    }

    @Test func legacyExportDropsDetailsButPreservesMarkdownAndOriginalBytes() throws {
        try fixture { parent, initial in
            let folder = LibraryFolder(name: "共享", profile: .init(summary: "项目资料", owner: "小组", color: .blue, icon: .book))
            let target = Document(title: "原名", body: "说明", folderID: folder.id)
            let note = Document(title: "手册", body: "参考 [[原名]]", folderID: folder.id,
                                tags: ["示例"], attributes: ["自定义": "内部备注"])
            let source = parent.appending(path: "附件.txt")
            try Data("保留完整原件".utf8).write(to: source)
            var library = try LibraryStore.organize(.create(folder), in: initial)
            library = try LibraryStore.save(target, in: library)
            library = try LibraryStore.save(note, in: library, importing: [source])
            library = try LibraryStore.organize(.orderDocuments(folder.id, [note.id, target.id]), in: library)
            let before = try bytes(library)
            let subset = try LibraryStore.export(library, to: parent.appending(path: "选集"), including: [note.id])
            let selection = try LibraryStore.load(at: subset.root)
            #expect(selection.documents.map(\.id) == [note.id])
            #expect(selection.documents.first?.references == ["原名": target.id])
            #expect(selection.documents.first?.attributes == note.attributes)
            let copy = try LibraryStore.exportLegacy(library, to: parent.appending(path: "兼容"))
            let loaded = try LibraryStore.load(at: copy.root)
            let index = try manifest(loaded)
            #expect(loaded.id != library.id && loaded.documents.count == library.documents.count)
            #expect(index.schema == Policy.schema && index.folders == nil)
            #expect(index.documents.allSatisfy {
                $0.attributes == nil && $0.references == nil && $0.position == nil && $0.folderID == nil && $0.tags == nil
            })
            let restored = try #require(loaded.documents.first { $0.id == note.id })
            #expect(restored.body == note.body && restored.references.isEmpty && restored.attributes.isEmpty)
            let original = try #require(index.documents.first { $0.id == note.id }?.sources.first)
            let copied = try Data(contentsOf: loaded.root.appending(path: original.path))
            #expect(try copied == Data(contentsOf: source))
            for page in index.documents {
                let exported = try Data(contentsOf: loaded.root.appending(path: page.path))
                #expect(try exported == Data(contentsOf: library.root.appending(path: page.path)))
            }
            #expect(try bytes(library) == before)
        }
    }

    @Test func manualOrderValidatesSiblingMembershipAndClearsMovedRanks() throws {
        try fixture { _, initial in
            let a = LibraryFolder(name: "甲")
            let b = LibraryFolder(name: "乙")
            let child = LibraryFolder(name: "下级", parentID: a.id)
            var library = initial
            for folder in [a, b, child] { library = try LibraryStore.organize(.create(folder), in: library) }
            let first = Document(title: "第一篇", body: "甲", folderID: a.id)
            let second = Document(title: "第二篇", body: "乙", folderID: a.id)
            let outside = Document(title: "另一组", body: "丙", folderID: b.id)
            for note in [first, second, outside] { library = try LibraryStore.save(note, in: library) }
            library = try LibraryStore.organize(.orderFolders(nil, [b.id, a.id]), in: library)
            library = try LibraryStore.organize(.editFolder(a.id, FolderProfile(summary: "甲目录", owner: "甲组")), in: library)
            library = try LibraryStore.organize(.orderDocuments(a.id, [second.id, first.id]), in: library)
            library = try LibraryStore.load(at: library.root)
            #expect(library.folders.first { $0.id == a.id }?.profile?.order == 1)
            #expect(library.folders.first { $0.id == b.id }?.profile?.order == 0)
            #expect(library.documents.first { $0.id == second.id }?.position == 0)
            #expect(library.documents.first { $0.id == first.id }?.position == 1)
            let before = try bytes(library)
            let invalid: [LibraryChange] = [
                .orderFolders(nil, []), .orderFolders(nil, [a.id]), .orderFolders(nil, [b.id, b.id]),
                .orderFolders(nil, [a.id, child.id]), .orderFolders(a.id, [UUID()]),
                .orderDocuments(a.id, []), .orderDocuments(a.id, [first.id]),
                .orderDocuments(a.id, [first.id, first.id]), .orderDocuments(a.id, [second.id, outside.id]),
                .orderDocuments(UUID(), [outside.id])
            ]
            for change in invalid {
                #expect(throws: Problem.self) { try LibraryStore.organize(change, in: library) }
            }
            #expect(try bytes(library) == before)
            library = try LibraryStore.organize(.moveDocuments([first.id], b.id), in: library)
            library = try LibraryStore.organize(.moveFolder(a.id, b.id), in: library)
            let moved = try LibraryStore.load(at: library.root)
            let page = try #require(moved.documents.first { $0.id == first.id })
            let row = try #require(moved.folders.first { $0.id == a.id })
            #expect(page.folderID == b.id && page.position == nil)
            #expect(row.parentID == b.id && row.profile?.order == nil && row.profile?.owner == "甲组")
        }
    }

    @Test func malformedDetailsLeaveTheManifestIntact() throws {
        try fixture { _, initial in
            let folder = LibraryFolder(name: "资料")
            let created = try LibraryStore.organize(.create(folder), in: initial)
            let library = try LibraryStore.save(Document(title: "记录", body: "已有正文", attributes: ["状态": "已验收"]), in: created)
            let before = try bytes(library)
            let countExceeded = Dictionary(uniqueKeysWithValues: (0...Policy.maxAttributes).map { ("字段\($0)", "值") })
            let fields = [
                ["": "值"], ["键": ""], ["键": "尾部空格 "], ["API": "值", "api": "重复"],
                ["键": "非法\n值"], [String(repeating: "键", count: Policy.maxAttributeName + 1): "值"],
                ["键": String(repeating: "值", count: Policy.maxAttributeValue + 1)], countExceeded
            ]
            for invalid in fields {
                var note = try #require(library.documents.first)
                note.attributes = invalid
                #expect(throws: Problem.self) { try LibraryStore.save(note, in: library) }
            }
            let profiles = [FolderProfile(owner: "\n"), FolderProfile(summary: String(repeating: "字", count: Policy.maxFolderSummary + 1))]
            for profile in profiles {
                #expect(throws: Problem.self) { try LibraryStore.organize(.editFolder(folder.id, profile), in: library) }
            }
            #expect(try bytes(library) == before)
            var invalid = try manifest(library)
            invalid.schema = Policy.organizationSchema
            try invalid.encoded().write(to: library.root.appending(path: Policy.manifest), options: .atomic)
            #expect(throws: Problem.self) { try LibraryStore.load(at: library.root) }
        }
    }
}
