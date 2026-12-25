import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("Markdown 整理后重新核对草稿基线")
struct MarkdownOrganizationTests {
    private enum Sample {
        static let library = "书稿", folder = "初稿", renamed = "归档", title = "章节"
        static let wiki = "Wiki", extensionName = "md", home = "本机草稿"
        static let tag = "已审", disk = "Cafe\u{301}", normalized = "Café"
        static let draft = "保留本机输入", latest = "继续修改\n", concurrent = "其他编辑器的版本"
        static let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        static let later = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let parent = LibraryFolder(name: Sample.folder)
        var home: URL { root.appending(path: Sample.home, directoryHint: .isDirectory) }
        var path: URL { root.appending(path: Sample.library, directoryHint: .isDirectory) }
        var article: URL {
            path.appending(path: Sample.wiki).appending(path: parent.name)
                .appending(path: Sample.title).appendingPathExtension(Sample.extensionName)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }

        func create() throws -> (Library, DraftStore, DraftRecord) {
            let fs = FileManager.default
            try fs.createDirectory(at: home, withIntermediateDirectories: true)
            let base = try LibraryStore.createMarkdown(at: path, name: Sample.library)
            let tree = try LibraryStore.organize(.create(parent), in: base)
            let note = Document(title: Sample.title, body: Sample.disk, folderID: parent.id)
            _ = try LibraryStore.save(note, in: tree)
            // Force a different filesystem timestamp without sleeps or clock precision assumptions.
            try fs.setAttributes([.modificationDate: Sample.earlier], ofItemAtPath: article.path)
            let library = try LibraryStore.load(at: path)
            let original = try #require(library.documents.first)
            var input = EditorInput(library: library, original: original, files: [], recovered: nil, asCopy: false)
            input.body = Sample.draft
            let draft = try input.draft(id: UUID(), library: library, original: original, existing: true)
            let store = try DraftStore.load(home: home).saving(draft)
            return (library, store, draft)
        }
    }

    @Test("已关闭草稿随父目录改名和文档移动更新，恢复时使用磁盘实存时间")
    func relocate() throws {
        let f = Fixture()
        defer { f.remove() }
        let (library, archive, draft) = try f.create()
        let renamed = try OrganizationCommit.apply(.rename(f.parent.id, Sample.renamed), in: library,
                                                   editors: [], drafts: archive)
        #expect(!renamed.draftFailure)
        let first = try #require(renamed.drafts?.items.first)
        #expect(first.matches(renamed.library))
        #expect(first.updated == draft.updated && first.body == draft.body)
        #expect(renamed.library.documents.first?.modified != library.documents.first?.modified)
        let moved = try OrganizationCommit.apply(.moveDocuments([draft.documentID], nil), in: renamed.library,
                                                 editors: [], drafts: renamed.drafts)
        #expect(!moved.draftFailure)
        let disk = try LibraryStore.load(at: f.path)
        let stored = try #require(try DraftStore.load(home: f.home).items.first)
        #expect(stored.matches(disk) && stored.folderID == nil)
        #expect(stored.id == draft.id && stored.body == Sample.draft)
        #expect(moved.drafts?.items == [stored])
    }

    @MainActor
    @Test("编辑时批量改标签，用回读时间和最近的输入重新生成草稿，标签页可继续保存")
    func activeEditor() throws {
        let f = Fixture()
        defer { f.remove() }
        let (library, archive, draft) = try f.create()
        let original = try #require(draft.original(in: library))
        let tab = EditorSession(library: library, document: original, files: [], recovered: draft)
        tab.input.body += Sample.latest
        let snapshot = OrganizationCommit.Editor(tab)
        let result = try OrganizationCommit.apply(.addTags([original.id], [Sample.tag]), in: library,
                                                  editors: [snapshot], drafts: archive)
        #expect(!result.draftFailure)
        let change = try #require(result.updates[tab.id])
        let current = try LibraryStore.load(at: f.path)
        let stored = try #require(try DraftStore.load(home: f.home).items.first)
        #expect(change.document.modified != original.modified)
        #expect(stored.matches(current) && stored.updated == draft.updated)
        #expect(stored.body == Sample.draft + Sample.latest && stored.tags == Sample.tag)
        tab.adoptOrganization(change, snapshot: snapshot, archive: result.drafts, failed: result.draftFailure)
        tab.checkSource(in: current)
        #expect(!tab.sourceChanged && tab.ready)
        #expect(tab.input.body == stored.body && tab.input.tags == stored.tags)
        let saved = try LibraryStore.save(tab.input.document(from: tab.original), in: current)
        #expect(saved.documents.first?.body == stored.body)
    }

    @Test("重算时间时拒绝外部正文变化，包括规范等价但字节不同的文本",
          arguments: [Sample.concurrent, Sample.normalized])
    func rejectConcurrentBody(_ body: String) throws {
        let f = Fixture()
        defer { f.remove() }
        let (library, _, draft) = try f.create()
        var planned = try #require(library.documents.first)
        planned.tags = [Sample.tag]
        func snapshot(_ document: Document) -> Library {
            Library(id: library.id, name: library.name, revision: UUID(), root: library.root,
                    documents: [document], folders: library.folders, hierarchical: true, markdownNative: true)
        }
        let preview = snapshot(planned)
        var external = planned
        external.modified = Sample.later
        external.body = body
        #expect(throws: Problem.self) {
            try OrganizationCommit.verifiedRewrites([planned.id], relocated: [], from: library,
                                                     preview: preview, committed: snapshot(external))
        }
        #expect(try DraftStore.load(home: f.home).items == [draft])
    }

    @Test("目录改名前复核本机草稿，其他进程新增草稿时不移动文件")
    func rejectStaleStore() throws {
        let f = Fixture()
        defer { f.remove() }
        let (library, archive, draft) = try f.create()
        let original = try #require(draft.original(in: library))
        let input = EditorInput(library: library, original: original, files: [], recovered: draft, asCopy: false)
        let copy = try input.independentDraft(in: library)
        let other = try DraftStore.load(home: f.home).saving(copy)
        #expect(throws: Problem.self) {
            try OrganizationCommit.apply(.rename(f.parent.id, Sample.renamed), in: library,
                                         editors: [], drafts: archive)
        }
        #expect(try DraftStore.load(home: f.home).items == other.items)
        #expect(try LibraryStore.load(at: f.path).folders == library.folders)
        #expect(FileManager.default.fileExists(atPath: f.article.path))
    }
}
