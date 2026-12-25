import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct OrganizationTests {
    private let fs = FileManager.default
    private enum Scale {
        static let chain = 2_048
        static let siblings = 2_048
    }

    private func fixture(_ test: (URL, Library) throws -> Void) throws {
        let parent = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: parent) }
        let library = try LibraryStore.create(at: parent.appending(path: "纸屿"), name: "手册")
        try test(parent, library)
    }

    private func bytes(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    private func index(_ library: Library) throws -> LibraryFormat.Manifest {
        try JSONDecoder().decode(LibraryFormat.Manifest.self, from: bytes(library))
    }

    private func document(_ dir: URL, name: String, text: String) throws -> URL {
        let url = dir.appending(path: name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @Test func migrationAndMetadataOnlyEdits() throws {
        try fixture { _, base in
            let a = try LibraryStore.save(Document(title: "旧版文档", body: "无需迁移正文"), in: base)
            let before = try bytes(a)
            let opened = try LibraryStore.load(at: a.root)
            #expect(try bytes(opened) == before)
            let old = try index(a)
            #expect(old.schema == Policy.schema && old.folders == nil)
            let original = try #require(a.documents.first)
            let folder = LibraryFolder(name: "运行手册")
            let b = try LibraryStore.organize(.create(folder), in: opened)
            #expect(try index(b).schema == Policy.organizationSchema)
            let c = try LibraryStore.organize(.moveDocuments([original.id], folder.id), in: b)
            let d = try LibraryStore.organize(.addTags([original.id], [" UAT ", "uat", "运维 交付"]), in: c)
            #expect(d.documents.first?.tags == ["UAT", "运维 交付"])
            #expect(d.documents.first?.matches("uat") == true)
            #expect(try LibraryStore.organize(.addTags([original.id], ["uat"]), in: d).revision == d.revision)
            let e = try LibraryStore.organize(.rename(folder.id, "上线前"), in: d)
            let f = try LibraryStore.organize(.renameLibrary("生产手册"), in: e)
            let loaded = try LibraryStore.load(at: a.root)
            let doc = try #require(loaded.documents.first)
            #expect(doc.id == original.id && doc.modified == original.modified && doc.folderID == folder.id)
            #expect(loaded.folders.first?.name == "上线前" && loaded.name == "生产手册")
            #expect(try index(loaded).documents.first?.version == old.documents.first?.version)
            #expect(loaded.documents == f.documents)
            var edited = doc
            edited.tags = ["UAT", "更新标签"]
            let labels = try LibraryStore.save(edited, in: loaded)
            #expect(labels.documents.first?.modified == original.modified)
            #expect(try index(labels).documents.first?.version == old.documents.first?.version)
            edited.body = "保留位置和标签"
            let revised = try LibraryStore.save(edited, in: labels)
            let saved = try #require(revised.documents.first)
            #expect(saved.tags == edited.tags && saved.folderID == folder.id)
            let untagged = try LibraryStore.organize(.removeTags([original.id], ["uat"]), in: revised)
            #expect(untagged.documents.first?.tags == ["更新标签"])
            #expect(throws: Problem.self) { try LibraryStore.organize(.rename(folder.id, "过期"), in: revised) }
        }
    }

    @Test func cyclesMovesAndBrokenReferences() throws {
        try fixture { _, base in
            let a = LibraryFolder(name: "交付")
            let b = LibraryFolder(name: "API", parentID: a.id)
            let c = LibraryFolder(name: "API")
            var lib = base
            for row in [a, b, c] { lib = try LibraryStore.organize(.create(row), in: lib) }
            let doc = Document(title: "文档", body: "内容", folderID: b.id)
            lib = try LibraryStore.save(doc, in: lib)
            let before = try bytes(lib)
            let changes: [LibraryChange] = [
                .create(c), .create(.init(name: "api")), .create(.init(name: "失效", parentID: UUID())),
                .rename(a.id, "Api"), .renameLibrary(" \n"), .moveFolder(a.id, b.id), .moveFolder(b.id, b.id),
                .moveFolder(c.id, a.id), .moveFolder(c.id, UUID()), .removeEmpty(a.id), .removeEmpty(b.id),
                .moveDocuments([doc.id], UUID()), .moveDocuments([doc.id, UUID()], nil), .moveDocuments([], a.id),
                .addTags([doc.id], []), .removeTags([UUID()], ["ok"]), .removeEmpty(UUID())
            ]
            for change in changes { #expect(throws: Problem.self) { try LibraryStore.organize(change, in: lib) } }
            #expect(throws: Problem.self) {
                try LibraryStore.save(Document(title: "失效", body: "内容", folderID: UUID()), in: lib)
            }
            #expect(try bytes(lib) == before)
            let moved = try LibraryStore.organize(.moveFolder(b.id, c.id), in: lib)
            let trimmed = try LibraryStore.organize(.removeEmpty(a.id), in: moved)
            #expect(trimmed.folders.first?.parentID == c.id)
            #expect(trimmed.documents.first?.folderID == b.id)
            #expect(try LibraryStore.load(at: base.root).folders == trimmed.folders)
        }
    }

    @Test func deepImportAndTagLimitAreAtomic() throws {
        try fixture { parent, base in
            let input = try document(parent, name: "原文.txt", text: "正文")
            let path = (1...Scale.chain).map { "层 \($0)" }
            let tags = (1...Policy.maxTags).map { "标记\($0)" }
            let first = try LibraryStore.importFiles([.init(url: input, folders: path)], into: base, tags: tags)
            let second = try LibraryStore.save(Document(title: "无标签", body: "测试"), in: first)
            let ids = Set(second.documents.map(\.id))
            let folder = try #require(first.folders.last)
            let before = try bytes(second)
            #expect(throws: Problem.self) { try LibraryStore.organize(.addTags(ids, ["多一个"]), in: second) }
            let root = try #require(first.folders.first)
            #expect(throws: Problem.self) {
                try LibraryStore.organize(.moveFolder(root.id, folder.id), in: second)
            }
            #expect(try bytes(second) == before)
            var reversed = Array(second.folders.reversed())
            let validated = try Organization.Tree(reversed)
            #expect(validated.folders.count == Scale.chain)
            reversed[reversed.index(before: reversed.endIndex)].parentID = UUID()
            #expect(throws: Problem.self) { try Organization.Tree(reversed) }
            let nested = LibraryFolder(name: "再加一层", parentID: folder.id)
            let deeper = try LibraryStore.organize(.create(nested), in: second)
            let imported = try LibraryStore.importFiles([.init(url: input, folders: ["再多一层"])], into: deeper, folderID: nested.id)
            let loaded = try LibraryStore.load(at: imported.root)
            #expect(loaded.folders.map(\.name) == path + [nested.name, "再多一层"])
            let originals = Set(loaded.documents.filter { !$0.sources.isEmpty }.map(\.id))
            let shared = try LibraryStore.export(loaded, to: parent.appending(path: "选集"), including: originals)
            #expect(shared.folders == loaded.folders)
            #expect(Set(shared.documents.map(\.id)) == originals)
            let removed = try LibraryStore.removeFolder(root.id, from: loaded, backupAt: parent.appending(path: "回收"))
            #expect(removed.folders.isEmpty)
            let restored = try LibraryStore.restoreFolder(from: parent.appending(path: "回收"), in: removed)
            #expect(restored.folders == loaded.folders)
            let moved = try LibraryStore.organize(.moveDocuments(ids, nil), in: restored)
            #expect(moved.documents.filter { ids.contains($0.id) }.allSatisfy { $0.folderID == nil })
            let changed = try LibraryStore.organize(.addTags(ids, ["标记1"]), in: moved)
            #expect(changed.documents.filter { ids.contains($0.id) }.allSatisfy { $0.tags.contains("标记1") })
        }
    }

    @Test func wideLibraryReloadAndManifestBudget() throws {
        try fixture { parent, base in
            var manifest = try index(base)
            let rows = (0..<Scale.siblings).map { LibraryFolder(name: "目录\($0)") }
            manifest.folders = rows
            manifest.prepareForWrite()
            try manifest.encoded().write(to: base.root.appending(path: Policy.manifest), options: .atomic)
            let wide = try LibraryStore.load(at: base.root)
            let tail = LibraryFolder(name: "末项")
            let bigger = try LibraryStore.organize(.create(tail), in: wide)
            #expect(try LibraryStore.load(at: bigger.root).folders == rows + [tail])
            let file = try document(parent, name: "资料.txt", text: "正文")
            let longName = String(repeating: "字", count: Policy.maxFolderName)
            let oversized = Array(repeating: longName, count: Policy.maxManifest / longName.utf8.count + 1)
            let before = try bytes(bigger)
            #expect(throws: Problem.self) {
                try LibraryStore.importFiles([.init(url: file, folders: oversized)], into: bigger)
            }
            #expect(try bytes(bigger) == before)
            #expect(try fs.contentsOfDirectory(atPath: base.root.appending(path: Policy.originals).path).isEmpty)
        }
    }

    @Test func batchImportPreservesRelativeStructureAndSkipsByFolder() throws {
        try fixture { parent, base in
            let root = LibraryFolder(name: "资料库")
            let work = try LibraryStore.organize(.create(root), in: base)
            let file = try document(parent, name: "交接.md", text: "第一份\n\n内容")
            #expect(try LibraryStore.inspectImport(file) == Data("第一份\n\n内容".utf8).count)
            let nested = parent.appending(path: "其他")
            try fs.createDirectory(at: nested, withIntermediateDirectories: false)
            let other = try document(nested, name: file.lastPathComponent, text: "同名异文")
            let batch: [ImportFile] = [
                .init(url: file, folders: ["API", "方案"]), .init(url: file, folders: ["api", "方案"]),
                .init(url: other, folders: ["API", "方案"]), .init(url: file, folders: ["回顾"])
            ]
            let saved = try LibraryStore.importFiles(batch, into: work, folderID: root.id, tags: ["开发", "开发"])
            #expect(saved.folders.map(\.name) == ["资料库", "API", "方案", "回顾"])
            #expect(saved.documents.count == 3)
            #expect(saved.documents.map(\.folderID) == [saved.folders[2].id, saved.folders[2].id, saved.folders[3].id])
            #expect(saved.documents.allSatisfy { $0.tags == ["开发"] && $0.sources.count == 1 && $0.title == "交接" })
            #expect(try fs.contentsOfDirectory(atPath: base.root.appending(path: Policy.originals).path).count == 2)
            let loaded = try LibraryStore.load(at: base.root)
            #expect(loaded.documents == saved.documents && loaded.folders == saved.folders)
            let repeatRun = try LibraryStore.importFiles(batch, into: loaded, folderID: root.id, tags: ["不同"])
            #expect(repeatRun.revision == saved.revision && repeatRun.documents == saved.documents)
        }
    }

    @Test func batchFailureLeavesNoPartialFoldersOrDocuments() throws {
        try fixture { parent, base in
            let first = try document(parent, name: "首篇.txt", text: "有效")
            let invalid = try document(parent, name: "末篇.pdf", text: "扩展名不符")
            #expect(throws: Problem.self) { try LibraryStore.inspectImport(invalid) }
            let link = parent.appending(path: "目录链接")
            try fs.createSymbolicLink(at: link, withDestinationURL: parent)
            #expect(throws: Problem.self) { try LibraryStore.inspectImport(link.appending(path: first.lastPathComponent)) }
            let firstItem = ImportFile(url: first, folders: ["目录"])
            let badBatches: [[ImportFile]] = [
                [], [firstItem, .init(url: invalid)], [firstItem, .init(url: first, folders: [".."])],
                Array(repeating: firstItem, count: Policy.maxBatchFiles + 1)
            ]
            for files in badBatches { #expect(throws: Problem.self) { try LibraryStore.importFiles(files, into: base) } }
            #expect(throws: Problem.self) { try LibraryStore.importFiles([firstItem], into: base, folderID: UUID()) }
            let loaded = try LibraryStore.load(at: base.root)
            #expect(loaded.folders.isEmpty && loaded.documents.isEmpty && loaded.revision == base.revision)
            #expect(try fs.contentsOfDirectory(atPath: base.root.appending(path: Policy.originals).path).isEmpty)
            #expect(try fs.contentsOfDirectory(atPath: base.root.appending(path: LibraryFormat.wiki).path).isEmpty)
        }
    }

    @Test func batchWriteConflictRollsBackStagedSources() throws {
        try fixture { parent, base in
            let inputs = try ["甲", "乙"].map { text in
                ImportFile(url: try document(parent, name: "\(text).txt", text: text), folders: ["归档"])
            }
            let sourceFolder = base.root.appending(path: Policy.originals)
            let digests = try inputs.map { LibraryFormat.sha(try Data(contentsOf: $0.url)) }.sorted()
            // Blobs are staged in path order. Cause the second write to fail after the first succeeds.
            let name = try #require(digests.last) + ".txt"
            let conflict = try document(sourceFolder, name: name, text: "原有文件")
            let before = try bytes(base)
            #expect(throws: Problem.self) { try LibraryStore.importFiles(inputs, into: base) }
            #expect(try bytes(base) == before)
            #expect(try fs.contentsOfDirectory(atPath: sourceFolder.path) == [name])
            #expect(try String(contentsOf: conflict, encoding: .utf8) == "原有文件")
            let reloaded = try LibraryStore.load(at: base.root)
            #expect(reloaded.documents.isEmpty && reloaded.folders.isEmpty)
        }
    }

    @Test func tagOnlyLibraryKeepsItsVersionWhenCleared() throws {
        try fixture { _, base in
            let note = Document(title: "检查", body: "正文", tags: ["项目"])
            let tagged = try LibraryStore.save(note, in: base)
            let initial = try index(tagged)
            #expect(initial.schema == Policy.organizationSchema && initial.folders == [])
            let cleared = try LibraryStore.organize(.removeTags([note.id], ["项目"]), in: tagged)
            let manifest = try index(cleared)
            #expect(manifest.schema == Policy.organizationSchema && manifest.folders == [])
            #expect(manifest.documents.first?.tags == nil)
            let invalid = LibraryFolder(id: note.id, name: "重复标识")
            #expect(throws: Problem.self) { try LibraryStore.organize(.create(invalid), in: cleared) }
            #expect(try LibraryStore.load(at: base.root).documents == cleared.documents)
        }
    }

    @Test func sharingAndRestoreKeepOnlyRequiredAncestry() throws {
        try fixture { parent, base in
            let a = LibraryFolder(name: "部门")
            let b = LibraryFolder(name: "交接", parentID: a.id)
            let c = LibraryFolder(name: "机密目录", parentID: a.id)
            let d = LibraryFolder(name: "空目录")
            var lib = base
            for folder in [a, b, c, d] { lib = try LibraryStore.organize(.create(folder), in: lib) }
            let shared = Document(title: "发给同事", body: "说明", folderID: b.id, tags: ["共享"])
            let secret = Document(title: "保密", body: "仅本人", folderID: c.id, tags: ["私有标签"])
            lib = try LibraryStore.save(shared, in: lib)
            lib = try LibraryStore.save(secret, in: lib)
            let entire = try LibraryStore.export(lib, to: parent.appending(path: "全部"))
            #expect(entire.folders == lib.folders && entire.documents == lib.documents)
            let part = try LibraryStore.export(lib, to: parent.appending(path: "部分"), including: [shared.id])
            #expect(part.folders == [a, b])
            #expect(try LibraryStore.load(at: part.root).documents == part.documents)
            let data = try bytes(part)
            #expect(!String(decoding: data, as: UTF8.self).contains(c.name))
            #expect(!String(decoding: data, as: UTF8.self).contains(secret.tags[0]))
            let item = try #require(lib.documents.first { $0.id == shared.id })
            let backup = parent.appending(path: "恢复")
            let reduced = try LibraryStore.remove(item, from: lib, backupAt: backup)
            #expect(try LibraryStore.load(at: backup).folders == [a, b])
            let restored = try LibraryStore.restore(from: backup, in: reduced)
            #expect(restored.documents.first == item)
            let secondBackup = parent.appending(path: "恢复二")
            let fewer = try LibraryStore.remove(item, from: restored, backupAt: secondBackup)
            let noFolder = try LibraryStore.organize(.removeEmpty(b.id), in: fewer)
            let atRoot = try LibraryStore.restore(from: secondBackup, in: noFolder)
            let original = try #require(atRoot.documents.first)
            #expect(original.folderID == nil && original.tags == item.tags && original.modified == item.modified)
        }
    }

    @Test func legacyExportFlattensOnlyTheNewCopy() throws {
        try fixture { parent, base in
            let file = try document(parent, name: "参考.txt", text: "完整原件")
            let inputs = ["上期", "下期"].map { ImportFile(url: file, folders: ["归档", $0]) }
            let imported = try LibraryStore.importFiles(inputs, into: base, tags: ["内部标签"])
            let current = try LibraryStore.save(Document(title: "手记", body: "原始正文"), in: imported)
            let before = try bytes(current)
            let root = parent.appending(path: "兼容")
            let legacy = try LibraryStore.exportLegacy(current, to: root)
            let loaded = try LibraryStore.load(at: root)
            let manifest = try index(legacy)
            #expect(manifest.schema == Policy.schema && manifest.folders == nil)
            #expect(manifest.documents.allSatisfy { $0.tags == nil && $0.folderID == nil })
            #expect(legacy.id != current.id && legacy.revision != current.revision)
            #expect(legacy.name == current.name && loaded.folders.isEmpty)
            let expected = current.documents.map { item in
                var flat = item
                flat.folderID = nil
                flat.tags = []
                return flat
            }
            #expect(legacy.documents == expected && loaded.documents == expected)
            for source in loaded.documents.flatMap(\.sources) {
                let url = try LibraryStore.sourceURL(source, in: loaded)
                #expect(try Data(contentsOf: url) == Data(contentsOf: file))
            }
            #expect(throws: Problem.self) { try LibraryStore.exportLegacy(current, to: root) }
            #expect(try bytes(current) == before)
            #expect(try LibraryStore.load(at: current.root).documents == current.documents)
        }
    }

    @Test func malformedSchemaAndLabels() throws {
        for name in ["", "   ", ".", "..", "a/b", "a:b", "a\\b", "a\0b", String(repeating: "字", count: Policy.maxFolderName + 1)] {
            #expect(throws: Problem.self) { try Organization.folderName(name) }
        }
        for tag in ["", "#未拆", "A，B", "a,b", String(repeating: "字", count: Policy.maxTagName + 1)] {
            #expect(throws: Problem.self) { try Organization.tags([tag]) }
        }
        #expect(try Organization.tags(["  UAT", "uat ", "项目 A"]) == ["UAT", "项目 A"])
        try fixture { _, base in
            var bad = try index(base)
            bad.folders = [LibraryFolder(name: "字段不能混入版本一")]
            let path = base.root.appending(path: Policy.manifest)
            try bad.encoded().write(to: path)
            #expect(throws: Problem.self) { try LibraryStore.load(at: base.root) }
            bad.schema = Policy.organizationSchema
            let id = UUID()
            bad.folders = [LibraryFolder(id: id, name: "环", parentID: id)]
            try bad.encoded().write(to: path)
            #expect(throws: Problem.self) { try LibraryStore.load(at: base.root) }
            bad.folders = [LibraryFolder(name: "断裂", parentID: UUID())]
            try bad.encoded().write(to: path)
            #expect(throws: Problem.self) { try LibraryStore.load(at: base.root) }
        }
    }
}
