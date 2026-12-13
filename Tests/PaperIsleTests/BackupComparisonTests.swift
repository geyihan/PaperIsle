import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct BackupComparisonTests {
    private let libraryID = UUID()

    private func library(_ documents: [Document] = [], folders: [LibraryFolder] = [],
                         name: String = "测试知识库", id: UUID? = nil) -> Library {
        Library(id: id ?? libraryID, name: name, revision: UUID(),
                root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                documents: documents, folders: folders)
    }

    private func original(id: UUID = UUID(), digest: Character = "f", name: String = "测试.txt",
                          text: String = "抽取文本") -> Source {
        Source(id: id, name: name, digest: String(repeating: digest, count: 64),
               segments: [Segment(locator: "位置", text: text)])
    }

    @Test func matchesStableIDsInsteadOfTitlesOrLocations() throws {
        let first = Document(title: "同名", body: "甲")
        let second = Document(title: "同名", body: "乙")
        let third = Document(title: "同名", body: "乙")
        let folder = LibraryFolder(name: "共用")
        let before = library([first, second], folders: [folder, LibraryFolder(name: "空")])
        let after = library([third, first], folders: [LibraryFolder(name: "空"), folder], name: "新库名")
        let diff = try BackupComparison(backup: before, current: after)
        #expect(diff.renamed)
        #expect(!diff.identical)
        #expect(diff.onlyInBackup == 1)
        #expect(diff.onlyInCurrent == 1)
        #expect(diff.unchangedDocuments == 1)
        #expect(diff.changedDocuments == 0)
        #expect(diff.documentChanges == 2)
        #expect(diff.onlyFoldersInBackup == 1)
        #expect(diff.onlyFoldersInCurrent == 1)
        #expect(diff.unchangedFolders == 1)
        #expect(diff.changedFolders == 0)
        #expect(diff.initialStatus(for: .document) == .backupOnly)
        #expect(diff.rows(.document, .backupOnly).first?.id == second.id)
        #expect(diff.rows(.document, .currentOnly).first?.id == third.id)
        #expect(diff.rows(.document, .same).first?.id == first.id)
    }

    @Test func allDocumentFieldsAndChangesInFolderHomepageAreAccountedFor() throws {
        let parent = LibraryFolder(name: "调整后")
        let child = LibraryFolder(name: "空栏目")
        var moved = child
        moved.name = "移动后"
        moved.parentID = parent.id
        moved.profile = FolderProfile(summary: "摘要", owner: "维护人", color: .green, icon: .book, order: 1)
        let first = Document(title: "原名", body: "原文", sources: [original()])
        var second = first
        second.title = "新名"
        second.body = "现文 [[保留的失效链接]]"
        second.tags = ["新标签"]
        second.attributes = ["状态": "完成"]
        second.references = ["保留的失效链接": UUID()]
        second.sources = [original(id: first.sources[0].id, digest: "b")]
        second.folderID = moved.id
        second.position = 1
        second.modified = first.modified.addingTimeInterval(1)
        let diff = try BackupComparison(backup: library([first], folders: [parent, child]),
                                        current: library([second], folders: [moved, parent]))
        #expect(diff.changedFolders == 1)
        #expect(diff.changedDocuments == 1)
        #expect(diff.initialStatus(for: .folder) == .changed)
        #expect(diff.rows(.document, .changed).first?.fields ==
                [.title, .body, .sources, .tags, .attributes, .links, .parent, .order, .date])
        #expect(diff.rows(.folder, .changed).first?.fields == [.title, .parent, .order, .profile])
        #expect(diff.backup.location(first.folderID) == "根目录")
        #expect(diff.current.location(second.folderID) == "调整后 / 移动后")
    }

    @Test func detectsDifferencesBetweenCanonicallyEquivalentBodies() throws {
        let document = Document(title: "同形字", body: "e\u{301}")
        var other = document
        other.body = "\u{e9}"
        #expect(document.body == other.body)
        let diff = try BackupComparison(backup: library([document]), current: library([other]))
        #expect(diff.rows(.document, .changed).first?.fields == [.body])
        other.body = document.body + "\r\n"
        let end = try BackupComparison(backup: library([document]), current: library([other]))
        #expect(end.changedDocuments == 1)
    }

    @Test func previewFocusesOnFirstDifferenceAndBoundsEachSide() throws {
        let prefix = String(repeating: "同", count: Policy.excerptLength)
        let doc = Document(title: "末尾追加", body: prefix)
        var extended = doc
        extended.body += "异" + prefix
        let diff = try BackupComparison(backup: library([doc]), current: library([extended]))
        let row = try #require(diff.rows(.document, .changed).first)
        let left = try #require(diff.bodyExcerpt(for: row, in: diff.backup))
        let right = try #require(diff.bodyExcerpt(for: row, in: diff.current))
        #expect(left == "…" + prefix.suffix(Desktop.contextLength))
        #expect(right.hasPrefix(left + "异"))
        #expect(right.hasSuffix("…"))
    }

    @Test func ignoresRootRevisionArrayOrderAndRegeneratedText() throws {
        let source = original()
        let first = Document(title: "有原件", body: "", sources: [source])
        let second = Document(title: "文档", body: "正文")
        var regenerated = first
        regenerated.sources = [original(id: source.id, text: "不同的抽取文本")]
        let diff = try BackupComparison(backup: library([first, second]), current: library([second, regenerated]))
        #expect(diff.identical)
        #expect(diff.unchangedDocuments == 2)
        #expect(diff.initialStatus(for: .document) == .same)
        #expect(diff.initialStatus(for: .folder) == .same)
        let renamed = try BackupComparison(backup: library(), current: library(name: "重命名"))
        #expect(renamed.renamed)
        #expect(!renamed.identical)
        #expect(renamed.documentChanges == 0)
        #expect(renamed.folderChanges == 0)
    }

    @Test func timestampOnlyAndFolderOrderOnlyRemainDistinct() throws {
        let folder = LibraryFolder(name: "目录")
        var ranked = folder
        ranked.profile = FolderProfile(order: 0)
        let doc = Document(title: "原文", body: "正文")
        var touched = doc
        touched.modified = doc.modified.addingTimeInterval(1)
        let diff = try BackupComparison(backup: library([doc], folders: [folder]),
                                        current: library([touched], folders: [ranked]))
        #expect(diff.rows(.document, .changed).first?.fields == [.date])
        #expect(diff.rows(.folder, .changed).first?.fields == [.order])
    }

    @Test func detectsOriginalIdentityFilenameAndOrderChanges() throws {
        let a = original(), b = original(digest: "b")
        let doc = Document(title: "原件", body: "", sources: [a, b])
        for sources in [[b, a], [original(id: a.id, name: "另名.txt"), b], [original(), b]] {
            var other = doc
            other.sources = sources
            let diff = try BackupComparison(backup: library([doc]), current: library([other]))
            #expect(diff.rows(.document, .changed).first?.fields == [.sources])
        }
    }

    @Test func allowsSharedOriginalBytesLegacyBindingsAndSelfMentionInText() throws {
        let first = Document(title: "甲", body: "[[甲]]", sources: [original()],
                             references: ["旧[标签]": UUID()])
        let second = Document(title: "乙", body: "", sources: [original()])
        let saved = library([first, second])
        let diff = try BackupComparison(backup: saved, current: saved)
        #expect(diff.identical)
    }

    @Test func deepFolderRenameDoesNotCountEveryDescendant() throws {
        var chain = [LibraryFolder(name: "起点")]
        for level in 1...2_048 {
            chain.append(LibraryFolder(name: "层\(level)", parentID: chain.last?.id))
        }
        let doc = Document(title: "深层文档", body: "正文", folderID: chain.last?.id)
        let old = library([doc], folders: chain.reversed())
        chain[0].name = "新起点"
        let diff = try BackupComparison(backup: old, current: library([doc], folders: chain))
        #expect(diff.changedFolders == 1)
        #expect(diff.unchangedFolders == chain.count - 1)
        #expect(diff.unchangedDocuments == 1)
        #expect(diff.current.location(doc.folderID).hasPrefix("…"))
        #expect(diff.current.location(doc.folderID).hasSuffix("层2048"))
    }

    @Test func malformedOrUnrelatedSnapshotsThrowInsteadOfPartiallyMatching() {
        let doc = Document(title: "题目", body: "正文")
        var selfLink = doc
        selfLink.references = [doc.title: doc.id]
        var first = LibraryFolder(name: "甲")
        let second = LibraryFolder(name: "乙", parentID: first.id)
        first.parentID = second.id
        let wrongValues = [
            library(name: " "),
            library(id: UUID()),
            library([doc, doc]),
            library([selfLink]),
            library([doc, Document(title: "资料重用文档标识", body: "", sources: [original(id: doc.id)])]),
            library([doc], folders: [LibraryFolder(id: doc.id, name: "文档同标识")]),
            library(folders: [first, second]),
            library(folders: [second]),
            library(folders: [LibraryFolder(name: "A"), LibraryFolder(name: "a")]),
            library([Document(title: "失效位置", body: "内容", folderID: UUID())]),
            library([Document(title: "标题", body: String(repeating: "a", count: Policy.maxNote + 1))]),
            library([Document(title: "题目", body: "", sources: [original(digest: "z")])]),
            library([Document(title: "题目", body: "", sources: [original(name: "../越界.txt")])])
        ]
        for value in wrongValues {
            #expect(throws: Problem.self) { try BackupComparison(backup: value, current: library()) }
            #expect(throws: Problem.self) { try BackupComparison(backup: library(), current: value) }
        }
    }

    @Test func cancellationPreventsAnEmptyPreviewFromAppearingComplete() async {
        let empty = library()
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try BackupComparison(backup: empty, current: empty)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
