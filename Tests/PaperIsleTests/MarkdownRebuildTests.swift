import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@Suite("Markdown 知识库本机状态")
struct MarkdownRebuildTests {
    private enum Fixture {
        static let title = "笔记"
        static let name = "离线示例"
        static let initial = "此前记录"
        static let external = "外部修订"
        static let current = "最终修订"
        static let before = "Wiki/笔记.md"
        static let after = "Wiki/改名.md"
        static let first = "original.sqlite"
        static let rebuilt = "rebuilt.sqlite"
    }

    @Test("从新目录重建索引保留同一条历史，正文与文件名来自磁盘")
    func rebuild() async throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let root = home.appending(path: Fixture.name, directoryHint: .isDirectory)
        let original = try LibraryStore.createMarkdown(at: root, name: Fixture.name)
        let note = Document(title: Fixture.title, body: Fixture.initial)
        let saved = try DocumentHistory.save(note, in: original, at: home)
        let key = EntryKey(library: saved.id, document: note.id)
        let index = LibraryDatabase(url: home.appending(path: Fixture.first))
        let first = try await index.matching(Fixture.initial, in: [Shelf(library: saved, mode: .editor)])
        #expect(first == [key])

        let url = root.appending(path: Fixture.after)
        try fs.moveItem(at: root.appending(path: Fixture.before), to: url)
        let bytes = try String(contentsOf: url, encoding: .utf8)
        try bytes.replacingOccurrences(of: Fixture.initial, with: Fixture.external)
            .write(to: url, atomically: true, encoding: .utf8)
        let loaded = try LibraryStore.load(at: root)
        let shelves = [Shelf(library: loaded, mode: .editor)]
        let rebuild = LibraryDatabase(url: home.appending(path: Fixture.rebuilt))
        let refreshed = try await index.matching(Fixture.external, in: shelves)
        let rebuilt = try await rebuild.matching(Fixture.external, in: shelves)
        let stale = try await rebuild.matching(Fixture.initial, in: shelves)
        #expect(refreshed == [key] && rebuilt == refreshed && stale.isEmpty)
        var edit = try #require(loaded.documents.first)
        #expect(edit.id == note.id && edit.title == url.deletingPathExtension().lastPathComponent)
        edit.body = Fixture.current
        let latest = try DocumentHistory.save(edit, in: loaded, at: home)
        #expect(latest.documents.first?.body == Fixture.current)
        let record = try #require(try DocumentHistory.list(key, at: home).records.first)
        #expect(try DocumentHistory.preview(record, for: key, at: home).body == Fixture.external)
        #expect(!fs.fileExists(atPath: root.appending(path: DocumentHistory.PolicyValues.directory).path))
    }

    @Test("标题或正文匹配都只提供候选，不继承原来关联，候选不能跨库")
    func identityHints() throws {
        let root = FileManager.default.temporaryDirectory
        let first = Document(title: Fixture.title, body: Fixture.initial)
        let second = Document(title: Fixture.name, body: Fixture.external)
        let candidate = Document(title: first.title, body: second.body)
        let id = UUID()
        let prior = Library(id: id, name: Fixture.name, revision: UUID(), root: root,
                            documents: [first, second], hierarchical: true, markdownNative: true)
        func snapshot(_ id: UUID) -> Library {
            Library(id: id, name: Fixture.name, revision: UUID(), root: root, documents: [candidate],
                    hierarchical: true, markdownNative: true, pendingIdentities: [candidate.id: Fixture.before])
        }
        let current = snapshot(id)
        let choices = try MarkdownIdentityHints.proposals(prior: prior, current: current)
        #expect(Set(choices[candidate.id] ?? []) == [first.id, second.id])
        #expect(current.documents.first?.id == candidate.id)
        #expect(try MarkdownIdentityHints.proposals(prior: prior, current: snapshot(UUID())).isEmpty)
    }
}
