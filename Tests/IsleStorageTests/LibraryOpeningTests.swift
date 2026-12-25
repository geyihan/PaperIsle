import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("识别和打开已有知识库")
struct LibraryOpeningTests {
    private enum Sample {
        static let root = "随笔"
        static let title = "林中小路"
        static let body = "冬日午后"
        static let renamed = "作品"
        static let ordinary = "普通资料"
        static let prior = "上次版本"
        static let alias = "替身"
        static let note = "简介.md"
        static let damaged = "损坏的清单"
    }

    private let fm = FileManager.default

    private func temporary(_ run: (URL) throws -> Void) throws {
        let parent = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: parent) }
        try run(parent)
    }

    private func book(in root: URL) throws -> Library {
        let empty = try LibraryStore.create(at: root.appending(path: Sample.root), name: Sample.root)
        return try LibraryStore.save(Document(title: Sample.title, body: Sample.body), in: empty)
    }

    @Test("另一台电脑打开同一文件夹时保留标识、版本和正文，写回原目录")
    func reopenAndWrite() throws {
        try temporary { home in
            let original = try book(in: home)
            let metadata = original.root.appending(path: Policy.manifest)
            let before = try Data(contentsOf: metadata)
            let preview = try #require(try LibraryOpening.inspect(original.root))
            #expect(preview.readOnlyReason == nil)
            let connected = try preview.confirmed(writable: true).library
            #expect(connected.id == original.id)
            #expect(connected.revision == original.revision)
            #expect(connected.root == original.root)
            #expect(connected.documents == original.documents)
            #expect(try Data(contentsOf: metadata) == before)
            var draft = try #require(connected.documents.first)
            draft.title = Sample.renamed
            let result = try LibraryStore.save(draft, in: connected)
            #expect(try LibraryStore.load(at: original.root).documents == result.documents)
            #expect(throws: Problem.self) { try preview.confirmed(writable: true) }
            #expect(throws: Problem.self) { try LibraryStore.save(draft, in: original) }
        }
    }

    @Test("普通目录进入导入预览，清单损坏、未完整下载、选中内部目录都不能误导入")
    func identifyMaterial() throws {
        try temporary { home in
            let root = try book(in: home).root
            let ordinary = home.appending(path: Sample.ordinary)
            try fm.createDirectory(at: ordinary, withIntermediateDirectories: false)
            try Data(Sample.body.utf8).write(to: ordinary.appending(path: Sample.note))
            #expect(try LibraryOpening.inspect(ordinary) == nil)
            for name in [Policy.originals, LibraryFormat.wiki] {
                #expect(throws: Problem.self) { try LibraryOpening.inspect(root.appending(path: name)) }
            }
            let manifest = root.appending(path: Policy.manifest)
            try Data(Sample.damaged.utf8).write(to: manifest)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(root) }
            try fm.removeItem(at: manifest)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(root) }
            let marker = ordinary.appending(path: "." + Policy.manifest + ".icloud")
            try Data().write(to: marker)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(ordinary) }
        }
    }

    @Test("预览后同路径被逐字相同副本替换，或者原文被修改时拒绝连接")
    func changedAfterPreview() throws {
        try temporary { home in
            let root = try book(in: home).root
            let preview = try #require(try LibraryOpening.inspect(root))
            let prior = home.appending(path: Sample.prior)
            try fm.moveItem(at: root, to: prior)
            try fm.copyItem(at: prior, to: root)
            #expect(throws: Problem.self) { try preview.confirmed(writable: false) }
            let copy = try #require(try LibraryOpening.inspect(root))
            let pages = try fm.contentsOfDirectory(at: root.appending(path: LibraryFormat.wiki),
                                                   includingPropertiesForKeys: nil)
            let page = try #require(pages.first)
            try Data(Sample.damaged.utf8).write(to: page)
            #expect(throws: Problem.self) { try copy.confirmed(writable: true) }
        }
    }

    @Test("路径被重定向，或清单为硬链接和符号链接时拒绝，原库不变")
    func unsafePaths() throws {
        try temporary { home in
            let live = try book(in: home)
            let alias = home.appending(path: Sample.alias)
            try fm.createSymbolicLink(at: alias, withDestinationURL: home)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(alias.appending(path: Sample.root)) }
            #expect(throws: Problem.self) { try LibraryOpening.inspect(home.appending(path: "../")) }
            let other = home.appending(path: Sample.ordinary)
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            let metadata = live.root.appending(path: Policy.manifest)
            let link = other.appending(path: Policy.manifest)
            try fm.linkItem(at: metadata, to: link)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(live.root) }
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(at: link, withDestinationURL: metadata)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(other) }
            #expect(try LibraryStore.load(at: live.root).documents == live.documents)
        }
    }

    @Test("备份包及其 Library 子目录不能直接作为编辑库打开")
    func protectArchive() throws {
        try temporary { home in
            try Data().write(to: home.appending(path: BackupRecord.metadataName))
            let inner = BackupRecord.payload(in: home)
            _ = try LibraryStore.create(at: inner, name: Sample.root)
            #expect(throws: Problem.self) { try LibraryOpening.inspect(home) }
            #expect(throws: Problem.self) { try LibraryOpening.inspect(inner) }
        }
    }

    @Test("云端未下载、未更新、离线占位和冲突优先于可读状态")
    func cloudStates() {
        typealias State = LibraryOpening.CloudState
        #expect(State(ubiquitous: false, conflict: false, status: nil, dataless: false) == .local)
        #expect(State(ubiquitous: true, conflict: false, status: .current, dataless: false) == .current)
        #expect(State(ubiquitous: true, conflict: false, status: .notDownloaded, dataless: false) == .downloading)
        #expect(State(ubiquitous: true, conflict: false, status: .downloaded, dataless: false) == .downloading)
        #expect(State(ubiquitous: false, conflict: false, status: nil, dataless: true) == .downloading)
        #expect(State(ubiquitous: true, conflict: true, status: .notDownloaded, dataless: true) == .conflict)
    }
}
