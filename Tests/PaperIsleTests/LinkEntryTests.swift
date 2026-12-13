import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LinkEntryTests {
    private let location = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let libraryID = UUID()

    private func shelf(_ documents: [Document], folders: [LibraryFolder] = [], mode: AccessMode = .local,
                       root: URL? = nil, id: UUID? = nil) -> Shelf {
        Shelf(library: Library(id: id ?? libraryID, name: "工作库", revision: UUID(), root: root ?? location,
                               documents: documents, folders: folders), mode: mode)
    }

    @Test func healthEntrySelectsExactLabelFromItsOwnCategory() throws {
        let body = "~~~md\r\n[[代码]]\r\n~~~\r\n[[手册]]，[[旧、名]]；[[待确认]] [[待确认]]。"
        let source = Document(title: "笔记", body: body, references: ["旧、名": UUID()])
        let shared = [source, Document(title: "手册", body: "一"), Document(title: "手册", body: "二")]
        let report = try LibraryHealthReport(shelf(shared))
        let cases: [(LibraryHealthGroup, String)] = [
            (.brokenLinks, "旧、名"), (.ambiguousLinks, "手册"), (.unboundLinks, "待确认")
        ]
        for (group, name) in cases {
            let row = try #require(report.rows[group]?.first)
            #expect(row.id == source.id)
            #expect(row.detail == name)
            #expect(report.linkMode(for: row, group: group) == .repair(label: name))
        }
        let orphan = try #require(report.rows[.isolated]?.first)
        #expect(report.linkMode(for: orphan, group: .isolated) == .connect)
        let other = try #require(report.rows[.unfiled]?.first)
        #expect(report.linkMode(for: other, group: .unfiled) == nil)
        for mode in [AccessMode.readOnly, .example] {
            let readOnly = try LibraryHealthReport(shelf(shared, mode: mode))
            for group in [LibraryHealthGroup.brokenLinks, .ambiguousLinks, .unboundLinks, .isolated] {
                let row = try #require(readOnly.rows[group]?.first)
                #expect(readOnly.linkMode(for: row, group: group) == nil)
            }
        }
    }

    @Test func brokenMetadataWithoutLiteralNeverOffersAnUnrelatedTarget() throws {
        let orphan = Document(title: "笔记", body: "示例 \u{60}[[旧绑定]]\u{60} 和 [[新目标]]。",
                              references: ["旧绑定": UUID()])
        let report = try LibraryHealthReport(shelf([orphan]))
        let broken = try #require(report.rows[.brokenLinks]?.first)
        #expect(broken.detail == "旧绑定")
        #expect(report.linkMode(for: broken, group: .brokenLinks) == nil)
        let pending = try #require(report.rows[.unboundLinks]?.first)
        #expect(report.linkMode(for: pending, group: .unboundLinks) == .repair(label: "新目标"))
    }

    @Test func linkRefreshUsesNewRevisionEvenWhenBodyDateIsIdentical() throws {
        let outer = LibraryFolder(name: "项目")
        let inner = LibraryFolder(name: "计划", parentID: outer.id)
        let folders = [outer, inner]
        let target = Document(title: "新名称", body: "内容", folderID: inner.id)
        let other = Document(title: "新名称", body: "同名")
        let inbound = Document(title: "来源", body: "[[旧名称]]", references: ["旧名称": UUID()])
        let prior = shelf([inbound, target, other], folders: folders)
        let opened = Entry(library: prior.library, mode: prior.mode, doc: inbound)
        let before = DocumentRelationIndex(opened)
        #expect(before.outgoing.first?.repairLabel == "旧名称")
        #expect(before.outgoing.first?.key == nil)
        var modified = inbound
        modified.references["旧名称"] = target.id
        let current = shelf([target, modified, other], folders: folders)
        let mounted = try #require(DocumentRelationIndex.mounted(opened, in: [current]))
        let after = DocumentRelationIndex(mounted)
        #expect(after.revision != before.revision)
        #expect(after.revision.modified == before.revision.modified)
        let link = try #require(after.outgoing.first)
        #expect(link.repairLabel == "旧名称")
        #expect(link.key?.document == target.id)
        #expect(link.detail.contains("项目 / 计划"))
        let result = DocumentRelationIndex(Entry(library: current.library, mode: current.mode, doc: target))
        #expect(result.incoming.first?.key?.document == inbound.id)
        #expect(result.incoming.first?.repairLabel == nil)
        let report = try LibraryHealthReport(current)
        #expect(report.rows[.brokenLinks] == nil)
        #expect(report.rows[.isolated]?.map(\.id) == [other.id])
    }

    @Test func changeOfMountPermissionsOrIdentityCannotRefreshTheWrongSource() {
        let source = Document(title: "来源", body: "[[目标]]")
        let active = shelf([source])
        let entry = Entry(library: active.library, mode: active.mode, doc: source)
        let other = location.appending(path: "副本")
        for shelves in [[], [shelf([source], mode: .readOnly)], [shelf([source], mode: .editor)],
                        [shelf([source], id: UUID())], [shelf([source], root: other)], [shelf([])]] {
            #expect(DocumentRelationIndex.mounted(entry, in: shelves) == nil)
        }
    }
}
