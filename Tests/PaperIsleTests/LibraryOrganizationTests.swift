import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LibraryOrganizationTests {
    private func library(_ folders: [LibraryFolder], documents: [Document] = []) -> Library {
        Library(id: UUID(), name: "产品手册", revision: UUID(), root: Desktop.myLibrary,
                documents: documents, folders: folders)
    }

    @Test func folderTraversalAndSubtreeSelection() {
        let first = LibraryFolder(name: "交付 1")
        let second = LibraryFolder(name: "交付 2")
        let topic = LibraryFolder(name: "操作系统", parentID: first.id)
        let part = LibraryFolder(name: "补丁说明", parentID: topic.id)
        let a = Document(title: "首页", body: "内容")
        let b = Document(title: "季度报告", body: "内容", folderID: first.id)
        let c = Document(title: "升级手册", body: "内容", folderID: part.id)
        let d = Document(title: "季度报告", body: "内容", folderID: second.id)
        let value = library([second, topic, first, part], documents: [a, b, c, d])
        #expect(value.children(of: nil).map(\.id) == [first.id, second.id])
        #expect(value.children(of: first.id) == [topic])
        #expect(value.folderPath(nil) == "根目录")
        #expect(value.folderPath(part.id) == "交付 1 / 操作系统 / 补丁说明")
        #expect(value.descendantIDs(of: first.id) == [first.id, topic.id, part.id])
        #expect(value.documentIDs(in: nil) == [a.id, b.id, c.id, d.id])
        #expect(value.documentIDs(in: first.id) == [b.id, c.id])
        #expect(value.documentIDs(in: part.id) == [c.id])
        #expect(value.documentIDs(in: UUID()).isEmpty)
        #expect(value.folderOptions(excluding: topic.id).map(\.id) == [nil, first.id, second.id])
        #expect(value.folderOptions().map(\.depth) == [0, 1, 2, 3, 1])
    }

    @Test func invalidHierarchyIsBounded() {
        var a = LibraryFolder(name: "周报")
        let b = LibraryFolder(name: "总结", parentID: a.id)
        a.parentID = b.id
        let orphan = LibraryFolder(name: "独立", parentID: UUID())
        let value = library([a, b, orphan])
        #expect(value.descendantIDs(of: a.id) == [a.id, b.id])
        #expect(value.folderOptions().count == 1)
        #expect(value.folderPath(orphan.id) == "文件夹不可用")
        #expect(value.folderPath(a.id) == "文件夹不可用")
    }

    @Test func deepFolderPickerCanSearchExcludeAndCreate() throws {
        let depth = 2_000
        var chain = [LibraryFolder]()
        for level in 1...depth {
            let folder = LibraryFolder(name: "第\(level)级", parentID: chain.last?.id)
            chain.append(folder)
        }
        let first = try #require(chain.first)
        let last = try #require(chain.last)
        let value = library(Array(chain.reversed()))
        let rows = value.folderOptions()
        let leaf = try #require(rows.last)
        #expect(rows.count == depth + 1)
        #expect(leaf.id == last.id && leaf.depth == depth)
        #expect(leaf.path == chain.map(\.name).joined(separator: " / "))
        #expect(leaf.path == value.folderPath(last.id))
        #expect(leaf.compactPath.hasPrefix("…") && leaf.compactPath.hasSuffix(last.name))
        #expect(value.descendantIDs(of: first.id).count == depth)
        #expect(value.folderOptions(excluding: first.id).count == 1)
        let query = "\(chain[depth - 2].name) / \(last.name)"
        #expect(Library.FolderOption.matching(rows, query: query).map(\.id) == [last.id])
        #expect(Library.FolderOption.matching(rows, query: first.name).count == depth)
        #expect(Library.FolderOption.matching(rows, query: first.name, includingDescendants: false).count == 1)
        let action = try OrganizationAction.create(parentID: last.id).change(in: value, text: "新增", destination: last.id)
        guard case .create(let folder) = action else { Issue.record("应能继续新建下级目录"); return }
        #expect(folder.parentID == last.id)
        #expect(throws: Problem.self) {
            try OrganizationAction.moveFolder(first.id).change(in: value, text: "", destination: last.id)
        }
    }

    @Test func wideFolderPickerDisambiguatesNamesAndLimitsQuery() throws {
        let siblings = (1...1_024).map { LibraryFolder(name: "项目\($0)") }
        let first = try #require(siblings.first)
        let last = try #require(siblings.last)
        let a = LibraryFolder(name: "API", parentID: first.id)
        let b = LibraryFolder(name: "API", parentID: last.id)
        let rows = library(siblings + [a, b]).folderOptions()
        #expect(rows.count == siblings.count + 3)
        #expect(Library.FolderOption.matching(rows, query: "api").map(\.id) == [a.id, b.id])
        #expect(Library.FolderOption.matching(rows, query: "\(last.name)/api").map(\.id) == [b.id])
        #expect(Library.FolderOption.matching(rows, query: "api\n").isEmpty)
        #expect(Library.FolderOption.matching(rows, query: String(repeating: "字", count: Policy.maxQuery + 1)).isEmpty)
    }

    @Test func tagTextUsesStorageNormalizationAndLimits() throws {
        #expect(try LibraryTags.parse("   ").isEmpty)
        let tags = try LibraryTags.parse("#项目 A #交付,运维，#Swift, swift, 交付")
        #expect(tags == ["项目 A", "交付", "运维", "Swift"])
        #expect(try LibraryTags.parse(tags.joined(separator: LibraryTags.separator)) == tags)
        let overLimit = (0...Policy.maxTags).map(String.init).joined(separator: ",")
        for raw in ["#", "a##b", ",c", "a,,b", "a，", "a\nb", String(repeating: "文", count: Policy.maxTagName + 1),
                    String(repeating: "\u{301}", count: Policy.maxRecord), overLimit] {
            #expect(throws: Problem.self) { try LibraryTags.parse(raw) }
        }
    }

    @Test func folderActionsAvoidUnsafeOrEmptyChanges() throws {
        let parent = LibraryFolder(name: "Current")
        let child = LibraryFolder(name: "二级", parentID: parent.id)
        let sibling = LibraryFolder(name: "备用")
        let value = library([parent, sibling, child])
        let new = try OrganizationAction.create(parentID: child.id).change(in: value, text: "  清单  ", destination: child.id)
        guard case .create(let folder) = new else { Issue.record("应生成新建文件夹操作"); return }
        #expect(folder.name == "清单" && folder.parentID == child.id)
        #expect(throws: Problem.self) {
            try OrganizationAction.moveFolder(parent.id).change(in: value, text: "", destination: child.id)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.renameFolder(sibling.id).change(in: value, text: "CURRENT", destination: nil)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.create(parentID: nil).change(in: value, text: "../外部", destination: nil)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.removeFolder(parent.id).change(in: value, text: "", destination: nil)
        }
        let change = try OrganizationAction.removeFolder(child.id).change(in: value, text: "", destination: nil)
        guard case .removeEmpty(let id) = change else { Issue.record("应仅删除空目录"); return }
        #expect(id == child.id)
    }

    @Test func documentActionsValidateWholeSelection() throws {
        let parent = LibraryFolder(name: "部门资料")
        let a = Document(title: "第一篇", body: "工作", tags: ["文档"])
        let b = Document(title: "第二篇", body: "摘要", folderID: parent.id, tags: ["Swift", "文档"])
        let library = library([parent], documents: [a, b])
        let selected: Set<UUID> = [a.id, b.id]
        let move = try OrganizationAction.moveDocuments(selected).change(in: library, text: "", destination: parent.id)
        guard case .moveDocuments(let ids, let target) = move else { Issue.record("应移动文档"); return }
        #expect(ids == selected && target == parent.id)
        let tag = try OrganizationAction.addTags(selected).change(in: library, text: "#Swift，待审", destination: nil)
        guard case .addTags(let selection, let labels) = tag else { Issue.record("应添加标签"); return }
        #expect(selection == selected && labels == ["Swift", "待审"])
        #expect(throws: Problem.self) {
            try OrganizationAction.removeFolder(parent.id).change(in: library, text: "", destination: nil)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.moveDocuments([a.id, UUID()]).change(in: library, text: "", destination: parent.id)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.removeTags(selected).change(in: library, text: "不存在", destination: nil)
        }
        #expect(throws: Problem.self) {
            try OrganizationAction.addTags(selected).change(in: library, text: "文档", destination: nil)
        }
        let allLabels = (1...Policy.maxTags).map(String.init).joined(separator: ",")
        #expect(throws: Problem.self) {
            try OrganizationAction.addTags(selected).change(in: library, text: allLabels, destination: nil)
        }
    }
}
