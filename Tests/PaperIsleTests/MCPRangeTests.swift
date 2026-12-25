import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("MCP 只读范围编辑")
struct MCPRangeTests {
    private struct Sample {
        let parent = LibraryFolder(name: "产品")
        let sibling = LibraryFolder(name: "技术")
        let child: LibraryFolder
        let shelf: Shelf

        init() {
            child = LibraryFolder(name: "手册", parentID: parent.id)
            shelf = Self.make([child, sibling, parent])
        }

        static func make(_ folders: [LibraryFolder]) -> Shelf {
            let docs = folders.map { Document(title: $0.name, body: "", folderID: $0.id) }
                + [Document(title: "根目录日报", body: "")]
            let library = Library(id: UUID(), name: "资料", revision: UUID(),
                                  root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                  documents: docs, folders: folders)
            return Shelf(library: library, mode: .local)
        }

        func grant(_ roots: [UUID]? = nil, imagePreviews: Bool = false) throws -> MCPAccess.Grant {
            var object: [String: Any] = ["id": shelf.id.uuidString, "path": shelf.library.root.path]
            if let roots { object["folderIDs"] = roots.map(\.uuidString) }
            if imagePreviews { object["imagePreviews"] = imagePreviews }
            return try JSONDecoder().decode(MCPAccess.Grant.self, from: JSONSerialization.data(withJSONObject: object))
        }
    }

    @Test("从关闭到指定范围，父子合并，多选和移除均按实际覆盖去重，根文档隐藏")
    func selection() throws {
        let example = Sample()
        var draft = MCPRangeDraft(shelf: example.shelf, previous: nil)
        #expect(draft.mode == .off)
        #expect(!draft.imagePreviews)
        #expect(draft.request == nil)
        draft.mode = .folders
        #expect(draft.request == nil)
        #expect(!draft.rows.contains { $0.id == example.child.id })
        draft.toggleExpansion(example.parent.id)
        #expect(draft.rows.first { $0.id == example.parent.id }?.count == 2)
        #expect(draft.rows.contains { $0.id == example.child.id })
        draft.select(UUID(), enabled: true)
        #expect(draft.roots.isEmpty)
        draft.select(example.child.id, enabled: true)
        #expect(draft.documentCount == 1)
        draft.select(example.sibling.id, enabled: true)
        draft.select(example.parent.id, enabled: true)
        draft.select(example.child.id, enabled: false)
        #expect(draft.documentCount == 3)
        #expect(draft.roots == [example.parent.id, example.sibling.id])
        #expect(draft.included == [example.parent.id, example.child.id, example.sibling.id])
        draft.select(example.parent.id, enabled: false)
        #expect(draft.included == [example.sibling.id])
        draft.select(example.sibling.id, enabled: false)
        #expect(draft.documentCount == 0)
        #expect(draft.request == nil)
        draft.mode = .all
        #expect(draft.documentCount == example.shelf.library.documents.count)
        try #require(draft.request).validate(shelves: [example.shelf])
    }

    @Test("旧整库授权可缩窄，已选子目录自动展开，替换须带原始授权，撤回无需在线")
    func editing() throws {
        let example = Sample()
        let legacy = try example.grant()
        var draft = MCPRangeDraft(shelf: example.shelf, previous: legacy)
        #expect(draft.mode == .all)
        #expect(draft.request == nil)
        draft.mode = .folders
        #expect(draft.request == nil)
        draft.select(example.child.id, enabled: true)
        guard case .allow(let selected, let roots, false, let previous) = draft.request else {
            Issue.record("未生成指定文件夹授权")
            return
        }
        #expect(selected.id == example.shelf.id)
        #expect(roots == [example.child.id])
        #expect(previous == legacy)
        let scoped = try example.grant([example.child.id])
        draft = MCPRangeDraft(shelf: example.shelf, previous: scoped)
        #expect(draft.rows.contains { $0.id == example.child.id })
        #expect(draft.request == nil)
        draft.mode = .all
        guard case .allow(_, nil, false, let existing) = draft.request else {
            Issue.record("未生成整库授权")
            return
        }
        #expect(existing == scoped)
        draft.mode = .off
        guard case .revoke(let id) = draft.request else {
            Issue.record("未生成撤回操作")
            return
        }
        #expect(id == example.shelf.id)
        try #require(draft.request).validate(shelves: [])
    }

    @Test("整库和文件夹可单独开启、撤回图片预览，保留原授权用于并发检查")
    func imagePermission() throws {
        let sample = Sample()
        let selections: [[UUID]?] = [nil, [sample.parent.id]]
        for selection in selections {
            let original = try sample.grant(selection)
            var draft = MCPRangeDraft(shelf: sample.shelf, previous: original)
            #expect(!draft.imagePreviews)
            draft.imagePreviews = true
            guard case .allow(_, let allowed, true, let previous) = draft.request else {
                Issue.record("未生成图片预览授权")
                return
            }
            #expect(allowed == original.folderIDs)
            #expect(previous == original)
            try #require(draft.request).validate(shelves: [sample.shelf])
            draft.imagePreviews = false
            #expect(draft.request == nil)

            let withImages = try sample.grant(selection, imagePreviews: true)
            draft = MCPRangeDraft(shelf: sample.shelf, previous: withImages)
            #expect(draft.imagePreviews)
            #expect(draft.request == nil)
            draft.imagePreviews = false
            guard case .allow(_, let retained, false, let active) = draft.request else {
                Issue.record("未生成仅文字授权")
                return
            }
            #expect(retained == original.folderIDs)
            #expect(active == withImages)
            draft.mode = .off
            guard case .revoke = draft.request else {
                Issue.record("关闭访问必须撤回全部权限")
                return
            }
        }
    }

    @Test("缺失任一授权目录即暂停，不自动恢复剩余范围，过期或异库的请求被拒绝")
    func stale() throws {
        let sample = Sample()
        let missing = UUID()
        let grant = try sample.grant([sample.child.id, missing])
        let inventory = MCPInventory(shelves: [sample.shelf], grants: [grant])
        #expect(!inventory.allowed(sample.shelf))
        #expect(inventory.detached.isEmpty)
        var draft = MCPRangeDraft(shelf: sample.shelf, previous: grant)
        #expect(draft.invalid)
        #expect(draft.request == nil)
        #expect(draft.included.isEmpty)
        draft.select(sample.child.id, enabled: true)
        let request = try #require(draft.request)
        try request.validate(shelves: [sample.shelf])
        #expect(throws: Problem.self) { try request.validate(shelves: []) }
        let other = try Sample().grant()
        #expect(throws: Problem.self) {
            try MCPPermission.allow(sample.shelf, replacing: other).validate(shelves: [sample.shelf])
        }
        for ids in [Set<UUID>(), [missing]] {
            #expect(throws: Problem.self) {
                try MCPPermission.allow(sample.shelf, folderIDs: ids).validate(shelves: [sample.shelf])
            }
        }
    }

    @Test("超过上限时保留上次勾选和篇数，改为共同上级仍可继续")
    func cap() {
        let parent = LibraryFolder(name: "上级目录")
        let children = (0...MCPAccess.maxFolderRoots).map { LibraryFolder(name: String($0), parentID: parent.id) }
        var draft = MCPRangeDraft(shelf: Sample.make(children + [parent]), previous: nil)
        draft.mode = .folders
        for folder in children { draft.select(folder.id, enabled: true) }
        #expect(draft.roots.count == MCPAccess.maxFolderRoots)
        #expect(draft.documentCount == MCPAccess.maxFolderRoots)
        #expect(draft.issue != nil)
        draft.select(parent.id, enabled: true)
        #expect(draft.issue == nil)
        #expect(draft.roots == [parent.id])
        #expect(draft.documentCount == children.count + 1)
    }
}
