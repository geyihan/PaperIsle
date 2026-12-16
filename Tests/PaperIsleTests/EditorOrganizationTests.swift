import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct EditorOrganizationTests {
    private let libraryID = UUID()
    private let project = LibraryFolder(name: "工程")
    private let archive = LibraryFolder(name: "归档")

    private func library(_ documents: [Document], folders: [LibraryFolder]? = nil) -> Library {
        Library(id: libraryID, name: "手册", revision: UUID(),
                root: FileManager.default.temporaryDirectory.appending(path: libraryID.uuidString),
                documents: documents, folders: folders ?? [project, archive])
    }

    private func editor(_ document: Document) -> EditorInput {
        EditorInput(library: library([document]), original: document, files: [], recovered: nil, asCopy: false)
    }

    private func merge(_ original: Document, _ current: Document, _ input: EditorInput) throws -> EditorInput {
        try EditorOrganization.merge(original: original, current: current, input: input, in: library([current]))
    }

    @Test func organizationPreservesUnfinishedFieldsAndAttachmentOperations() throws {
        let source = Source(name: "原文.txt", digest: String(repeating: "a", count: 64), segments: [])
        let original = Document(title: "说明", body: "正文", sources: [source], tags: ["记录"])
        var current = original
        current.folderID = archive.id
        current.position = 0
        current.tags = ["已核对"]
        var input = editor(original)
        input.title = ""
        input.body = "写了一半的 e\u{301}"
        input.attributes = [.init(name: "负责人", value: "")]
        input.files = [FileManager.default.temporaryDirectory.appending(path: "待导入.md")]
        input.removedIDs = [source.id]
        input.pendingFiles = ["待确认.txt"]
        input.pendingRemovals = [source.name]

        let result = try merge(original, current, input)
        var expected = input
        expected.folderID = archive.id
        expected.tags = "已核对"
        #expect(result == expected)
        #expect(result.body.utf8.elementsEqual(input.body.utf8))
        #expect(throws: Problem.self) { try result.document(from: current) }
    }

    @Test func movingToRootCanRetireTheOriginalFolderAndKeepPartialTags() throws {
        let original = Document(title: "说明", body: "正文", folderID: project.id, tags: ["草稿"], position: 0)
        var current = original
        current.folderID = nil
        current.position = nil
        var input = editor(original)
        input.tags = "#草稿，"
        let result = try EditorOrganization.merge(original: original, current: current, input: input,
                                                  in: library([current], folders: []))
        #expect(result.folderID == nil)
        #expect(result.tags == input.tags)
        #expect(throws: Problem.self) { try result.document(from: current) }
        current.tags = []
        #expect(throws: Problem.self) { try merge(original, current, input) }
    }

    @Test func foldersResolveOnlyToUnambiguousLiveDestinations() throws {
        let original = Document(title: "说明", body: "正文", folderID: project.id)
        var current = original
        var input = editor(original)
        input.folderID = nil
        current.tags = ["记录"]
        #expect(try merge(original, current, input).folderID == nil)
        current.folderID = archive.id
        #expect(throws: Problem.self) { try merge(original, current, input) }
        input.folderID = archive.id
        #expect(try merge(original, current, input).folderID == archive.id)
        input.folderID = UUID()
        #expect(throws: Problem.self) { try merge(original, original, input) }
        current.folderID = input.folderID
        #expect(throws: Problem.self) { try merge(original, current, input) }
    }

    @Test func independentTagEditsKeepBothAdditionsAndHonorBothDeletions() throws {
        let original = Document(title: "说明", body: "正文", tags: ["项目", "保留", "审校"])
        var current = original
        current.tags = ["项目", "保留", "外部"]
        current.position = Policy.maxTopics - 1
        var input = editor(original)
        input.body += "，编辑中"
        input.tags = "#保留 #审校,本地"
        let result = try merge(original, current, input)
        let proposed = try result.document(from: current)
        #expect(proposed.tags == ["保留", "本地", "外部"])
        #expect(proposed.position == current.position)
        #expect(proposed.body == input.body)
        #expect(try merge(current, current, result) == result)
    }

    @Test func normalizedUnchangedLabelsFollowRenamesAndMatchingEditsKeepRawInput() throws {
        let original = Document(title: "说明", body: "正文", tags: ["草稿", "Swift"])
        var current = original
        current.tags = ["终稿", "Swift"]
        var input = editor(original)
        input.tags = "#草稿 #Swift"
        #expect(try merge(original, current, input).tags == "终稿，Swift")
        input.tags = " #终稿, Swift "
        #expect(try merge(original, current, input).tags == input.tags)
        input.tags = "草稿，Swift，归档"
        current.tags = ["草稿", "SWIFT"]
        #expect(try merge(original, current, input).tags == "草稿，SWIFT，归档")
    }

    @Test func conflictingRenamesSpellingsAndOrderingNeverGuess() {
        let original = Document(title: "说明", body: "正文", tags: ["草稿"])
        var current = original
        current.tags = ["已核对"]
        var input = editor(original)
        for raw in ["", "待确认", "草稿，", "#", "草稿\n", String(repeating: "a", count: LibraryTags.maxInputBytes + 1)] {
            input.tags = raw
            #expect(throws: Problem.self) { try merge(original, current, input) }
        }
        current.tags = ["草稿", "Swift"]
        for raw in ["草稿，SWIFT", "Swift，草稿"] {
            input.tags = raw
            #expect(throws: Problem.self) { try merge(original, current, input) }
        }
    }

    @Test func rejectsInvalidStoredMetadataAndOverfullMergedTags() {
        let original = Document(title: "说明", body: "正文")
        var input = editor(original)
        var current = original
        for position in [-1, Policy.maxTopics] {
            current.position = position
            #expect(throws: Problem.self) { try merge(original, current, input) }
        }
        current.position = nil
        for labels in [[""], ["重复", "重复"], ["Swift", "swift"], ["错误,格式"], [" 空格"]] {
            current.tags = labels
            #expect(throws: Problem.self) { try merge(original, current, input) }
        }
        current.tags = (0..<Policy.maxTags).map(String.init)
        input.tags = "新增"
        #expect(throws: Problem.self) { try merge(original, current, input) }
    }

    @Test func requiresCurrentDocumentFromTheSelectedLibrary() {
        let original = Document(title: "说明", body: "正文")
        var current = original
        current.tags = ["已整理"]
        var input = editor(original)
        for documents in [[], [original], [current, current]] {
            #expect(throws: Problem.self) {
                try EditorOrganization.merge(original: original, current: current, input: input, in: library(documents))
            }
        }
        let replacement = Document(title: original.title, body: original.body, modified: original.modified)
        #expect(throws: Problem.self) { try merge(original, replacement, input) }
        input.libraryID = UUID()
        #expect(throws: Problem.self) { try merge(original, current, input) }
    }

    @Test func rejectsByteChangesEvenWhenSwiftStringsCompareEqual() {
        let composed = "é", decomposed = "e\u{301}"
        let target = UUID()
        let segment = Segment(locator: composed, text: composed)
        let source = Source(name: composed + ".txt", digest: String(repeating: "a", count: 64), segments: [segment])
        let original = Document(title: composed, body: composed, sources: [source],
                                attributes: [composed: composed], references: [composed: target])
        let input = editor(original)
        func reject(_ edit: (inout Document) -> Void) {
            var current = original
            current.tags = ["已整理"]
            edit(&current)
            #expect(throws: Problem.self) { try merge(original, current, input) }
        }
        reject { $0.title = decomposed }
        reject { $0.body = decomposed }
        reject { $0.attributes = [decomposed: composed] }
        reject { $0.attributes = [composed: decomposed] }
        reject { $0.references = [decomposed: target] }
        reject { $0.references = [composed: UUID()] }
        reject { $0.modified = .distantPast }
        reject { $0.sources = [] }
        reject { $0.sources = [Source(name: source.name, digest: source.digest, segments: [segment])] }
        reject { $0.sources = [Source(id: source.id, name: decomposed + ".txt", digest: source.digest, segments: [segment])] }
        for changed in [Segment(locator: decomposed, text: composed), Segment(locator: composed, text: decomposed)] {
            reject { $0.sources = [Source(id: source.id, name: source.name, digest: source.digest, segments: [changed])] }
        }
    }
}
