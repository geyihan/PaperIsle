import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct TagPlanTests {
    private func fixture(_ body: (Library) throws -> Void) throws {
        let fs = FileManager.default
        let workspace = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try fs.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: workspace) }
        let file = workspace.appending(path: "引用.txt")
        try "原件".write(to: file, atomically: true, encoding: .utf8)
        let folder = LibraryFolder(name: "子目录")
        var lib = try LibraryStore.create(at: workspace.appending(path: "知识库"), name: "手册")
        lib = try LibraryStore.organize(.create(folder), in: lib)
        let rows = [
            Document(title: "目标", body: "独立", tags: ["SRE"]),
            Document(title: "重叠", body: "正文", tags: ["API", "交付", "sre", "保留"]),
            Document(title: "子目录", body: "摘要", folderID: folder.id, tags: ["交付", "api", "验收"]),
            Document(title: "单一", body: "正文", tags: ["Api"])
        ]
        for doc in rows.reversed() {
            lib = try LibraryStore.save(doc, in: lib, importing: doc.folderID == nil ? [] : [file])
        }
        try body(lib)
    }

    @Test func mergeUsesDestinationSpellingAndPreservesDocumentMetadata() throws {
        try fixture { library in
            let plan = try TagPlan(.renameTag("api", " sRe "), in: library)
            #expect(plan.kind == .merge)
            #expect(plan.source == "API" && plan.destination == "SRE" && plan.overlapping == 1)
            #expect(plan.updates.count == 3)
            #expect(try LibraryStore.load(at: library.root).revision == library.revision)
            let result = try LibraryStore.organize(plan.change, in: library)
            #expect(result.documents.map(\.tags) == [["SRE"], ["交付", "sre", "保留"], ["交付", "SRE", "验收"], ["SRE"]])
            #expect(result.revision != library.revision)
            for (before, after) in zip(library.documents, result.documents) {
                var projected = before
                projected.tags = plan.updates[before.id] ?? before.tags
                #expect(projected == after)
            }
            let loaded = try LibraryStore.load(at: library.root)
            #expect(result.documents == loaded.documents)
            #expect(throws: Problem.self) { try LibraryStore.organize(.deleteTag("sre"), in: library) }
            #expect(try LibraryStore.load(at: library.root).revision == result.revision)
        }
    }

    @Test func renameCaseCorrectionAndLastTagRemoval() throws {
        try fixture { library in
            let normalize = try TagPlan(.renameTag("API", "API"), in: library)
            #expect(normalize.kind == .rename && normalize.updates.count == 2)
            let corrected = try LibraryStore.organize(normalize.change, in: library)
            let renamed = try LibraryStore.organize(.renameTag("api", " 后端接口 "), in: corrected)
            #expect(renamed.documents.map(\.tags) == [["SRE"], ["后端接口", "交付", "sre", "保留"], ["交付", "后端接口", "验收"], ["后端接口"]])
            let plan = try TagPlan(.deleteTag("后端接口"), in: renamed)
            #expect(plan.kind == .delete && plan.destination == nil)
            let result = try LibraryStore.organize(plan.change, in: renamed)
            #expect(result.documents.map(\.tags) == [["SRE"], ["交付", "sre", "保留"], ["交付", "验收"], []])
            #expect(try LibraryStore.load(at: library.root).documents == result.documents)
        }
    }

    @Test func rejectsEmptyInvalidOrStaleLabelsWithoutChangingManifest() throws {
        try fixture { library in
            let manifest = library.root.appending(path: Policy.manifest)
            let original = try Data(contentsOf: manifest)
            let invalid = ["", " ", "\napi", "ok\t", "#号", "多,个", "，", "零\0",
                           String(repeating: "字", count: Policy.maxTagName + 1),
                           "a" + String(repeating: "\u{301}", count: Policy.maxTagName * MemoryLayout<Unicode.Scalar>.size)]
            for value in invalid {
                #expect(throws: Problem.self) { try LibraryStore.organize(.renameTag("API", value), in: library) }
                #expect(throws: Problem.self) { try LibraryStore.organize(.deleteTag(value), in: library) }
            }
            #expect(throws: Problem.self) { try LibraryStore.organize(.renameTag("不存在", "API"), in: library) }
            #expect(throws: Problem.self) { try LibraryStore.organize(.renameTag("保留", "保留"), in: library) }
            #expect(throws: Problem.self) { try TagPlan(.renameLibrary("其他"), in: library) }
            #expect(try Data(contentsOf: manifest) == original)
        }
    }

    @Test func canonicalUnicodeMatchesAndFullTagListKeepsCapacity() throws {
        let tag = "Café"
        let token = "cafe\u{301}"
        let id = UUID()
        let labels = (1..<Policy.maxTags).map(String.init) + [tag]
        let updated = try TagPlan(.renameTag(token, "饮品"), rows: [(id, labels)])
        #expect(updated.updates[id]?.last == "饮品")
        #expect(updated.updates[id]?.count == Policy.maxTags)
        #expect(throws: Problem.self) { try TagPlan(.deleteTag(token), rows: [(id, [tag]), (id, [tag])]) }
    }
}
