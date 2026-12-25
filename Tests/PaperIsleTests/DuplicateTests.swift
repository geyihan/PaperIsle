import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

struct DuplicateTests {
    private func shelf(_ docs: [Document], mode: AccessMode = .local,
                       id: UUID = UUID(), revision: UUID = UUID()) -> Shelf {
        let url = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
        return Shelf(library: Library(id: id, name: "验收", revision: revision, root: url, documents: docs), mode: mode)
    }

    private func withLibrary(_ run: (URL, Library) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let library = try LibraryStore.create(at: home.appending(path: "资料库"), name: "验收")
        try run(home, library)
    }

    @Test func separatesTitlesFromExactNonblankBodies() throws {
        let time = Date(timeIntervalSinceReferenceDate: 100)
        let first = Document(title: "Résumé", body: " A\nB", modified: time, tags: ["手册"])
        let next = Document(title: "RE\u{301}SUME\u{301}", body: " A\nb", modified: time)
        let match = Document(title: "记录", body: " A\nB", modified: time.addingTimeInterval(1))
        let docs = [first, next, match, Document(title: "去空格", body: "A\nB"),
                    Document(title: "分解", body: "e\u{301}"), Document(title: "组合", body: "é"),
                    Document(title: "空白一", body: "\n"), Document(title: "空白二", body: "\n")]
        let index = try DuplicateIndex(shelf(docs))
        #expect(index.groups[.body]?.count == 1)
        #expect(index.groups[.body]?.first?.members.map(\.document) == [match.id, first.id])
        let byTitle = try #require(index.groups[.title]?.first)
        #expect(Set(byTitle.members.map(\.document)) == [first.id, next.id])
        #expect(index.groups[.source] == nil)
        let comparison = DuplicateComparison(first, next)
        #expect(comparison.changes.fields.contains { $0.label == "标签" && $0.old == "手册" })
        #expect(comparison.changes.lines.contains { $0.kind == .removed && $0.content == "B" })
        #expect(comparison.changes.lines.contains { $0.kind == .added && $0.content == "b" })
    }

    @Test func crossLibraryCopiesRequireBothSidesAndDoNotPermitEdits() throws {
        let common = Document(title: "同标题", body: "同正文")
        let localOnly = [Document(title: "内部", body: "内部"), Document(title: "内部", body: "内部")]
        let related = Document(title: "引用", body: "[[同标题]] [[别名]]",
                               references: ["同标题": common.id, "别名": common.id])
        let local = shelf(localOnly + [common, related])
        let copy = shelf([common], mode: .editor)
        let index = try DuplicateIndex(local, other: copy)
        let keys = try #require(index.groups[.body]?.first?.members)
        #expect(index.groups[.body]?.count == 1)
        #expect(keys.map(\.library) == [local.id, copy.id])
        #expect(keys.map(\.document) == [common.id, common.id])
        let left = try #require(keys.first)
        let right = try #require(keys.last)
        #expect(index.incoming[left] == 1)
        #expect(index.incoming[right] == nil)
        #expect(try index.resolve(right, in: [local,copy]).library.id == copy.id)
        #expect(throws: Problem.self) { _ = try index.resolve(left, in: [local,copy], writing: true) }
        #expect(throws: Problem.self) { _ = try DuplicateIndex(local, other: local) }
    }

    @Test func comparesAttachmentNamesAndBytesWithoutCountingPerImportIDs() throws {
        let digest = String(repeating: "a", count: 64)
        let another = String(repeating: "b", count: 64)
        let a = Source(name: "运维.txt", digest: digest, segments: [])
        let b = Source(name: "运维.txt", digest: another, segments: [])
        let renamed = Source(name: "运维副本.md", digest: digest, segments: [])
        let left = Document(title: "原版", body: "", sources: [a])
        let right = Document(title: "原版", body: "", sources: [renamed,b])
        let diff = DuplicateComparison(left, right)
        #expect(diff.attachments.count == 2)
        #expect(diff.attachments.first?.right == renamed.name)
        #expect(diff.attachments.last?.left == nil)
        #expect(diff.attachments.last?.right == b.name)
        #expect(diff.changes.fields.isEmpty)
        var reordered = right
        reordered.sources.reverse()
        #expect(DuplicateComparison(right, reordered).sourceOrderChanged)
        #expect(!diff.sourceOrderChanged)
        let index = try DuplicateIndex(shelf([left,right]))
        #expect(index.groups[.source]?.count == 1)
        #expect(index.groups[.source]?.first?.id.identity == digest)
        #expect(index.groups[.body] == nil)
    }

    @Test func usageCountsSharedFilesOnceAndChecksUndo() throws {
        try withLibrary { root, initial in
            let text = root.appending(path: "交付.txt")
            let copy = root.appending(path: "改名.TXT")
            let other = root.appending(path: "副本.md")
            let bytes = Data("交付说明".utf8)
            for url in [text, copy, other] { try bytes.write(to: url) }
            var library = initial
            for (offset, url) in [text, copy, other].enumerated() {
                library = try LibraryStore.save(Document(title: "记录\(offset)", body: ""), in: library, importing: [url])
            }
            let active = Shelf(library: library, mode: .local)
            let before = try Data(contentsOf: library.root.appending(path: Policy.manifest))
            let report = try DuplicateReport(active)
            #expect(try Data(contentsOf: library.root.appending(path: Policy.manifest)) == before)
            let group = try #require(report.index.groups[.source]?.first)
            let counted = try #require(report.storage[group.id.identity])
            #expect(counted.files == 2 && counted.references == 3)
            #expect(counted.bytes == bytes.count * 2)
            let key = try #require(group.members.first(where: { report.index.entries[$0]?.doc.sources.first?.name == copy.lastPathComponent }))
            let base = try #require(group.members.first(where: { $0 != key }))
            #expect(throws: Problem.self) { _ = try report.removalTarget(key, comparedWith: key, group: group.id, in: [active]) }
            let entry = try report.removalTarget(key, comparedWith: base, group: group.id, in: [active])
            let backup = root.appending(path: "回收站")
            library = try LibraryStore.remove(entry.doc, from: library, backupAt: backup)
            #expect(try LibraryStore.usage(of: library).originalBytes == bytes.count * 2)
            #expect(throws: Problem.self) { _ = try DuplicateReport(active) }
            let restored = try LibraryStore.restore(from: backup, in: library)
            #expect(restored.documents.contains(entry.doc))
            #expect(try LibraryStore.usage(of: restored).originalBytes == bytes.count * 2)
        }
    }

    @Test func rejectsStaleOrReadonlyCandidatesAndMalformedInput() throws {
        let doc = Document(title: "复核", body: "正文")
        let active = shelf([doc])
        let id = EntryKey(library: active.id, document: doc.id)
        let index = try DuplicateIndex(active)
        for mode in [AccessMode.example, .readOnly] {
            let locked = Shelf(library: active.library, mode: mode)
            let preview = try DuplicateIndex(locked)
            #expect(throws: Problem.self) { _ = try preview.resolve(id, in: [locked], writing: true) }
            #expect(throws: Problem.self) { _ = try index.resolve(id, in: [locked], writing: true) }
        }
        #expect(throws: Problem.self) { _ = try index.resolve(id, in: [], writing: true) }
        #expect(throws: Problem.self) { _ = try index.resolve(id, in: [shelf([doc], id: active.id)], writing: true) }
        var edited = doc
        edited.body = "变化"
        let changed = shelf([edited], id: active.id, revision: active.library.revision)
        #expect(throws: Problem.self) { _ = try index.resolve(id, in: [changed], writing: true) }
        #expect(throws: Problem.self) { _ = try DuplicateIndex(shelf([doc,doc])) }
        var invalid = doc
        invalid.sources = [.init(name: "拒绝.md", digest: "非法摘要", segments: [])]
        #expect(throws: Problem.self) { _ = try DuplicateIndex(shelf([invalid])) }
        #expect(throws: Problem.self) { _ = try DuplicateIndex(shelf(Array(repeating: doc, count: Policy.maxTopics + 1))) }
    }

    @Test func oneLargeGroupStoresMembersWithoutGeneratingEveryPair() throws {
        let docs = (0..<Policy.maxTopics).map { Document(title: "记录\($0)", body: "确认完成") }
        let index = try DuplicateIndex(shelf(docs))
        #expect(index.groups[.body]?.count == 1)
        #expect(index.groups[.body]?.first?.members.count == Policy.maxTopics)
        #expect(index.groups[.title] == nil)
    }
}
