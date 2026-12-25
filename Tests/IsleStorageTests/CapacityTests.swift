import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct CapacityTests {
    private let fs = FileManager.default

    private func fixture(_ action: (URL, Library) throws -> Void) throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: root) }
        try action(root, LibraryStore.create(at: root.appending(path: "测试库"), name: "测试库"))
    }

    @Test func sharedBlobsAreCountedOnceAndDetachmentIsReversible() throws {
        try fixture { dir, initial in
            let a = dir.appending(path: "共用.txt"), b = dir.appending(path: "独占.txt")
            let common = Data("请保留共用文件".utf8), exclusive = Data("独占的资料".utf8)
            try common.write(to: a)
            try exclusive.write(to: b)
            let first = Document(title: "甲", body: "甲的记录")
            let second = Document(title: "乙", body: "")
            let one = try LibraryStore.save(first, in: initial, importing: [a, b])
            let two = try LibraryStore.save(second, in: one, importing: [a])
            let usage = try LibraryStore.usage(of: two)
            #expect(usage.originals.count == 2)
            #expect(usage.originalBytes == common.count + exclusive.count)
            #expect(usage.originals.first { $0.name == a.lastPathComponent }?.references == 2)
            let copy = try LibraryStore.export(two, to: dir.appending(path: "版本"), including: [first.id])
            let old = try #require(two.documents.first { $0.id == first.id })
            let other = try #require(two.documents.first { $0.id == second.id })
            let ids = Set(old.sources.map(\.id))
            #expect(throws: Problem.self) { try LibraryStore.save(old, in: two, removing: [UUID()]) }
            #expect(throws: Problem.self) { try LibraryStore.save(other, in: two, removing: Set(other.sources.map(\.id))) }
            let changed = try LibraryStore.save(old, in: two, removing: ids)
            let remaining = try LibraryStore.usage(of: changed)
            #expect(remaining.originalBytes == common.count)
            #expect(remaining.originals.first?.references == 1)
            #expect(try fs.contentsOfDirectory(atPath: initial.root.appending(path: Policy.originals).path).count == 1)
            #expect(throws: Problem.self) { try LibraryStore.replaceDocument(first.id, in: two, from: copy) }
            #expect(throws: Problem.self) { try LibraryStore.replaceDocument(second.id, in: changed, from: copy) }
            let moved = LibraryFolder(name: "新位置")
            let folder = try LibraryStore.organize(.create(moved), in: changed)
            let here = try LibraryStore.organize(.moveDocuments([first.id], moved.id), in: folder)
            let restored = try LibraryStore.replaceDocument(first.id, in: here, from: copy)
            let document = try #require(restored.documents.first { $0.id == first.id })
            #expect(document.folderID == moved.id && document.sources == old.sources)
            #expect(try LibraryStore.usage(of: restored).originalBytes == usage.originalBytes)
            #expect(try Data(contentsOf: b) == exclusive)
            #expect(try LibraryStore.load(at: initial.root).documents == restored.documents)
        }
    }

    @Test func tamperedInputAndChangedBlobAreRejectedBeforePublication() throws {
        try fixture { dir, initial in
            let source = dir.appending(path: "样例.txt")
            try Data("已确认文本".utf8).write(to: source)
            let hash = try LibraryStore.importDigest(source)
            let checked = ImportFile(url: source, folders: ["试验"], expectedDigest: hash)
            try Data("另一份文本".utf8).write(to: source)
            #expect(throws: Problem.self) { try LibraryStore.importFiles([checked], into: initial) }
            #expect(throws: Problem.self) { try LibraryStore.importFiles([.init(url: source, expectedDigest: "")], into: initial) }
            #expect(try LibraryStore.load(at: initial.root).folders.isEmpty)
            let added = try LibraryStore.importFiles([.init(url: source)], into: initial)
            let original = try #require(added.documents.first?.sources.first)
            let url = try LibraryStore.sourceURL(original, in: added)
            let before = try Data(contentsOf: url)
            let file = StoredFile(checked: before, digest: original.digest, from: try LibraryFiles(added.root))
            try Data("已改的内容".utf8).write(to: url)
            #expect(throws: Problem.self) { try file.read(LibraryFormat.Original(original).path) }
            #expect(throws: Problem.self) { try LibraryStore.load(at: added.root) }
        }
    }

    @Test func largeLibraryCanBeEditedReopenedAndSharedBeyondPreviousLimits() throws {
        try fixture { dir, base in
            let manifestURL = base.root.appending(path: Policy.manifest)
            var manifest = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: Data(contentsOf: manifestURL))
            let fields = Dictionary(uniqueKeysWithValues: (1...Policy.maxAttributes).map {
                ("属性\($0)", String(repeating: "A", count: Policy.maxAttributeValue))
            })
            let body = String(repeating: "𠀀", count: Policy.maxNote - 1)
            for index in 0...Policy.Legacy.maxTopics {
                let doc = Document(title: "验收 \(index)", body: body, attributes: fields)
                let bytes = try LibraryFormat.Page.markdown(doc)
                let page = LibraryFormat.Page(doc, markdown: bytes)
                try bytes.write(to: base.root.appending(path: page.path))
                manifest.documents.append(page)
            }
            manifest.prepareForWrite()
            try manifest.encoded().write(to: manifestURL)
            let reopened = try LibraryStore.load(at: base.root)
            let usage = try LibraryStore.usage(of: reopened)
            #expect(reopened.documents.count > Policy.Legacy.maxTopics)
            #expect(usage.manifestBytes > Policy.Legacy.maxManifest)
            #expect(usage.contentBytes > Policy.Legacy.maxLibrary && usage.contentBytes < Policy.maxLibrary)
            let original = try #require(reopened.documents.last)
            var edited = original
            edited.title = "新标题"
            let updated = try LibraryStore.save(edited, in: reopened)
            let loaded = try LibraryStore.load(at: base.root)
            #expect(loaded.revision == updated.revision && loaded.documents.first?.title == edited.title)
            #expect(loaded.documents.first?.matches("新标题") == true)
            let archive = try LibraryStore.export(loaded, to: dir.appending(path: "节选"), including: [edited.id])
            #expect(archive.documents.count == 1)
            #expect(try LibraryStore.load(at: archive.root).documents.first?.body == body)
            let legacy = dir.appending(path: "不兼容")
            #expect(throws: Problem.self) { try LibraryStore.exportLegacy(loaded, to: legacy) }
            #expect(!fs.fileExists(atPath: legacy.path))
        }
    }
}
