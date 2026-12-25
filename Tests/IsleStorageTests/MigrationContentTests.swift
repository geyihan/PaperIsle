import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite struct MigrationContentTests {
    private static let libraryID = UUID()
    private static let rootFolderID = UUID()
    private static let childFolderID = UUID()
    private static let firstDocID = UUID()
    private static let secondDocID = UUID()
    private static let refTargetID = UUID()
    private static let otherTargetID = UUID()
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private static let later: TimeInterval = 3600
    private static let manual = "manual"

    private static let defaultFolders = [
        LibraryFolder(id: rootFolderID, name: "Root"),
        LibraryFolder(id: childFolderID, name: "Child", parentID: rootFolderID),
    ]

    private static let defaultDocuments = [
        Document(id: firstDocID, title: "First", body: "caf\u{00E9}", modified: baseDate,
                 folderID: rootFolderID, references: [manual: refTargetID]),
        Document(id: secondDocID, title: "Second", body: "plain", modified: baseDate,
                 folderID: childFolderID),
    ]

    private static let source = makeLibrary(rootPath: "/legacy", hierarchical: false, markdownNative: false)

    private static func makeLibrary(
        rootPath: String = "/native",
        documents: [Document] = defaultDocuments,
        folders: [LibraryFolder] = defaultFolders,
        hierarchical: Bool = true,
        markdownNative: Bool = true,
        pendingIdentities: [UUID: String] = [:]
    ) -> Library {
        Library(id: libraryID, name: "Fixture", revision: UUID(),
                root: URL(fileURLWithPath: rootPath), documents: documents, folders: folders,
                hierarchical: hierarchical, markdownNative: markdownNative,
                pendingIdentities: pendingIdentities)
    }

    @Test("允许文档顺序、修改时间、版本路径变化及新增推断引用")
    func allowsOrderTimeAndInferredReferences() throws {
        var first = Self.defaultDocuments[0]
        first.modified = Self.baseDate.addingTimeInterval(Self.later)
        first.references["inferred"] = Self.otherTargetID
        var second = Self.defaultDocuments[1]
        second.modified = first.modified.addingTimeInterval(Self.later)
        try MigrationContent.verify(Self.source, Self.makeLibrary(documents: [second, first]))
    }

    @Test("正文需按字节完全一致且拒绝 Unicode 规范化差异")
    func rejectsUnicodeNormalizedBody() {
        var docs = Self.defaultDocuments
        docs[0].body = "cafe\u{0301}"
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, Self.makeLibrary(documents: docs)) }
    }

    @Test("拒绝已有手动引用目标被篡改")
    func rejectsChangedManualReference() {
        var docs = Self.defaultDocuments
        docs[0].references[Self.manual] = Self.otherTargetID
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, Self.makeLibrary(documents: docs)) }
    }

    @Test("拒绝目录父级层级关系发生变化")
    func rejectsChangedFolderParent() {
        var folders = Self.defaultFolders
        folders[1].parentID = nil
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, Self.makeLibrary(folders: folders)) }
    }

    @Test("拒绝重复文档")
    func rejectsDuplicateDocument() {
        let docs = [Self.defaultDocuments[0], Self.defaultDocuments[0]]
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, Self.makeLibrary(documents: docs)) }
    }

    @Test("拒绝缺失文档")
    func rejectsMissingDocument() {
        let docs = [Self.defaultDocuments[0]]
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, Self.makeLibrary(documents: docs)) }
    }

    @Test("拒绝存在未解析的 pendingIdentities")
    func rejectsPendingIdentities() {
        let native = Self.makeLibrary(pendingIdentities: [Self.firstDocID: "pending"])
        #expect(throws: (any Error).self) { try MigrationContent.verify(Self.source, native) }
    }
}
