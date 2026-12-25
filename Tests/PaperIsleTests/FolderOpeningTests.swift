import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("选择知识库文件夹的连接权限")
struct FolderOpeningTests {
    private typealias Choice = FolderOpeningChoice
    private enum Sample {
        static let name = "旅行随笔", section = "自然", note = "湖边.md", body = "下午的湖风"
        static let original = "编辑库", duplicate = "另一份"
        static let state = "本机设置.json"
    }
    private let fm = FileManager.default

    private func exercise(_ run: (LibraryOpening, URL) throws -> Void) throws {
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appending(path: Sample.name, directoryHint: .isDirectory)
        _ = try LibraryStore.create(at: root, name: Sample.name)
        let preview = try #require(try LibraryOpening.inspect(root))
        try run(preview, folder)
    }

    @Test("个人库可明确选择原地编辑或订阅读取，两者在本机重启后保持各自权限")
    func personal() throws {
        try exercise { preview, folder in
            let choice = try Choice.resolve(preview, shelves: [], mounts: [], publications: [])
            #expect(choice == .personal)
            #expect(throws: Problem.self) { try choice.access(for: .show) }
            for action in [Choice.Action.edit, .read] {
                let mode = try choice.access(for: action)
                let expected: AccessMode = action == .edit ? .editor : .readOnly
                #expect(mode == expected)
                let shelf = Shelf(library: preview.library, mode: mode)
                let file = folder.appending(path: Sample.state)
                var state = LocalState()
                try state.register(shelf)
                try state.save(to: file)
                let restored = try LocalState.read(from: file)
                #expect(restored.mounts == [shelf.mount])
                #expect((restored.baselines?.isEmpty == false) == (mode == .readOnly))
                let next = try Choice.resolve(preview, shelves: [shelf], mounts: restored.mounts, publications: [])
                #expect(try next.access(for: .show) == mode)
                #expect(throws: Problem.self) { try next.access(for: .edit) }
            }
        }
    }

    @Test("已挂载的异路径副本、同路径其他库、重叠根目录与失效连接都不覆盖")
    func protectIdentity() throws {
        try exercise { preview, folder in
            let library = preview.library
            let copy = try LibraryStore.export(library, to: folder.appending(path: Sample.duplicate))
            let original = Shelf(library: library, mode: .editor)
            let other = Shelf(library: copy, mode: .editor)
            let changed = Mount(id: UUID(), path: library.root.path, mode: .editor)
            #expect(throws: Problem.self) { try Choice.resolve(preview, shelves: [other], mounts: [], publications: []) }
            #expect(throws: Problem.self) { try Choice.resolve(preview, shelves: [], mounts: [changed], publications: []) }
            #expect(throws: Problem.self) { try Choice.resolve(preview, shelves: [], mounts: [other.mount], publications: []) }
            let nested = Library(id: UUID(), name: Sample.section, revision: UUID(), root: folder, documents: [])
            let parent = Shelf(library: nested, mode: .local)
            #expect(throws: Problem.self) { try Choice.resolve(preview, shelves: [parent], mounts: [], publications: []) }
            #expect(throws: Problem.self) {
                try Choice.resolve(preview, shelves: [original, other], mounts: [], publications: [])
            }
        }
    }

    @Test("未连接的只读订阅、发布目录及损坏的发布记录都不能被文件夹入口切换成可写")
    func readOnlySafeguards() throws {
        try exercise { preview, folder in
            let library = preview.library
            let mount = Shelf(library: library, mode: .readOnly).mount
            let source = folder.appending(path: Sample.original)
            let version = PublicationRecord.Version(revision: library.revision, digest: String(repeating: "a", count: PublicationPolicy.digestLength),
                                                    name: library.name, documentCount: library.documents.count, date: .now)
            let publication = PublicationRecord(id: library.id, sourceID: UUID(), sourcePath: source.path,
                                                folderID: nil, path: library.root.path, version: version, pending: false, prior: nil)
            try publication.validate()
            for choice in [
                try Choice.resolve(preview, shelves: [], mounts: [mount], publications: []),
                try Choice.resolve(preview, shelves: [], mounts: [], publications: [publication]),
                try Choice.resolve(preview, shelves: [], mounts: [], publications: nil)
            ] {
                #expect(try choice.access(for: .read) == .readOnly)
                #expect(throws: Problem.self) { try choice.access(for: .edit) }
            }
        }
    }

    @Test("普通 Markdown 文件夹保留所选根目录和子目录，嵌套的已有知识库不重复导入")
    func recursiveImport() throws {
        try exercise { preview, folder in
            let section = folder.appending(path: Sample.section, directoryHint: .isDirectory)
            try fm.createDirectory(at: section, withIntermediateDirectories: false)
            try Data(Sample.body.utf8).write(to: section.appending(path: Sample.note))
            #expect(try LibraryOpening.inspect(folder) == nil)
            let scan = try ImportScan.scan([folder])
            #expect(scan.skips[.managed] == FolderOpeningUI.single)
            let candidate = try #require(scan.files.first)
            #expect(candidate.file.folders == [folder.lastPathComponent, Sample.section])
            #expect(try LibraryStore.load(at: preview.library.root).documents.isEmpty)
        }
    }
}
