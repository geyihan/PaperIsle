import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("笔记、导入和移动前的 MCP 可见范围")
struct MCPDestinationTests {
    private struct Record: Encodable {
        let id: UUID
        let path: String
        let folderIDs: [UUID]?
        let imagePreviews: Bool?
    }

    private enum Sample {
        static let library = "资料库", section = "工作", shared = "Manual", child = "示例", personal = "日报"
        static let folded = "manual", nested = "附录", invalid = ".."
        static let document = "示例.md", daily = "日报.md"
        static let failure = Problem("授权不可用")
    }

    private let library: Library
    private let section: LibraryFolder
    private let shared: LibraryFolder
    private let child: LibraryFolder
    private let personal: LibraryFolder

    init() {
        section = LibraryFolder(name: Sample.section)
        shared = LibraryFolder(name: Sample.shared, parentID: section.id)
        child = LibraryFolder(name: Sample.child, parentID: shared.id)
        personal = LibraryFolder(name: Sample.personal)
        library = Library(id: UUID(), name: Sample.library, revision: UUID(),
                          root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                          documents: [], folders: [child, section, personal, shared])
    }

    private func grant(_ roots: [UUID]? = nil, path: String? = nil, id: UUID? = nil,
                       imagePreviews: Bool? = nil) throws -> MCPAccess.Grant {
        let input = Record(id: id ?? library.id, path: path ?? library.root.path, folderIDs: roots, imagePreviews: imagePreviews)
        return try JSONDecoder().decode(MCPAccess.Grant.self, from: JSONEncoder().encode(input))
    }

    private func preview(_ folder: UUID?, _ placement: MCPDestination.Placement = .document) -> MCPDestination {
        MCPDestination.preview(in: library, folderID: folder, placement: placement) { [try grant([shared.id])] }
    }

    @Test("默认根目录、日报和上级不在范围内，授权根和后代均可读取")
    func documents() {
        #expect(preview(nil) == .notGranted)
        #expect(preview(section.id) == .notGranted)
        #expect(preview(shared.id) == .readable(imagePreviews: false))
        #expect(preview(child.id) == .readable(imagePreviews: false))
        #expect(preview(personal.id) == .notGranted)
        #expect(preview(UUID()) == .unavailable)
    }

    @Test("图文提示仅出现在实际可读位置，局部导入和独立授权子目录保留提示")
    func images() throws {
        let allowed = try grant([shared.id], imagePreviews: true)
        func status(_ folder: UUID?, _ placement: MCPDestination.Placement = .document) -> MCPDestination {
            MCPDestination.preview(in: library, folderID: folder, placement: placement) { [allowed] }
        }
        #expect(status(child.id) == .readable(imagePreviews: true))
        #expect(status(child.id).title != preview(child.id).title)
        #expect(status(personal.id) == .notGranted)
        #expect(status(personal.id, .movingFolder(section.id)) == .partialFolder(imagePreviews: true))
        let paths = [[section.name, shared.name], [personal.name]]
        #expect(status(nil, .imports(paths)) == .partialImport(readable: 1, selected: paths.count, imagePreviews: true))
        let all = try grant(imagePreviews: true)
        #expect(MCPDestination.preview(in: library, folderID: nil) { [all] } == .readable(imagePreviews: true))
    }

    @Test("按库和路径匹配，整库兼容，授权缺失与损坏显示不同状态")
    func identity() throws {
        let otherPath = library.root.appending(path: Sample.personal).path
        let foreign = try grant(path: otherPath)
        let replaced = try grant(id: UUID())
        let stale = try grant([shared.id, UUID()])
        #expect(MCPDestination.preview(in: library, folderID: nil) { [try grant()] } == .readable(imagePreviews: false))
        #expect(MCPDestination.preview(in: library, folderID: child.id) { [] } == .notGranted)
        #expect(MCPDestination.preview(in: library, folderID: nil) { [foreign, replaced] } == .notGranted)
        #expect(MCPDestination.preview(in: library, folderID: child.id) { [stale] } == .unavailable)
        #expect(MCPDestination.preview(in: library, folderID: nil) { throw Sample.failure } == .unavailable)
    }

    @Test("保留层级匹配已授权目录，新增子目录沿用父级，路径相同的资料分别计数")
    func imports() {
        let path = [section.name, Sample.folded, Sample.nested]
        let mixed = [path, path, [personal.name], []]
        #expect(preview(nil, .imports(mixed)) == .partialImport(readable: 2, selected: mixed.count, imagePreviews: false))
        #expect(preview(section.id, .imports([[Sample.folded, Sample.nested]])) == .readable(imagePreviews: false))
        #expect(preview(shared.id, .imports([[Sample.nested], []])) == .readable(imagePreviews: false))
        #expect(preview(personal.id, .imports([[shared.name]])) == .notGranted)
        #expect(preview(nil, .imports([])) == .unavailable)
        #expect(preview(nil, .imports([[Sample.invalid]])) == .unavailable)
        let oversized = Array(repeating: path, count: Policy.maxBatchFiles + 1)
        #expect(preview(nil, .imports(oversized)) == .unavailable)
    }

    @Test("移动时区分继承授权、独立授权和局部授权，预览不改现有目录")
    func moves() {
        #expect(preview(nil, .movingFolder(child.id)) == .notGranted)
        #expect(preview(personal.id, .movingFolder(shared.id)) == .readable(imagePreviews: false))
        #expect(preview(shared.id, .movingFolder(personal.id)) == .readable(imagePreviews: false))
        #expect(preview(personal.id, .movingFolder(section.id)) == .partialFolder(imagePreviews: false))
        #expect(preview(child.id, .movingFolder(shared.id)) == .unavailable)
        #expect(preview(nil, .movingFolder(UUID())) == .unavailable)
        #expect(preview(child.id) == .readable(imagePreviews: false))
        #expect(preview(personal.id) == .notGranted)
    }

    @Test("混合导入和批量移动的预览与实际 MCP 快照一致")
    func outcomes() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let initial = try LibraryStore.create(at: home.appending(path: Sample.library), name: Sample.library)
        let prepared = try LibraryStore.organize(.create(section), in: initial)
        let target = try LibraryStore.organize(.create(shared), in: prepared)
        let permission = try grant([shared.id], path: target.root.path, id: target.id)
        let files = [
            ImportFile(url: home.appending(path: Sample.document), folders: [Sample.folded, Sample.nested]),
            ImportFile(url: home.appending(path: Sample.daily), folders: [Sample.personal])
        ]
        for file in files { try Data(file.url.lastPathComponent.utf8).write(to: file.url) }
        let status = MCPDestination.preview(in: target, folderID: section.id,
                                            placement: .imports(files.map(\.folders))) { [permission] }
        #expect(status == .partialImport(readable: 1, selected: files.count, imagePreviews: false))
        let imported = try LibraryStore.importFiles(files, into: target, folderID: section.id)
        #expect(try permission.load().documents.map(\.title) == [Sample.child])
        let batch = Set(imported.documents.map(\.id))
        #expect(MCPDestination.preview(in: imported, folderID: shared.id) { [permission] } == .readable(imagePreviews: false))
        let moved = try LibraryStore.organize(.moveDocuments(batch, shared.id), in: imported)
        #expect(try Set(permission.load().documents.map(\.id)) == batch)
        #expect(MCPDestination.preview(in: moved, folderID: nil) { [permission] } == .notGranted)
        _ = try LibraryStore.organize(.moveDocuments(batch, nil), in: moved)
        #expect(try permission.load().documents.isEmpty)
    }
}
