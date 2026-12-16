import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划列表原地新建与连续保存")
struct InlineTaskDraftTests {
    private enum DataSet {
        static let root = "准备分享", child = "检查图表", leaf = "核对说明", note = "本机备注"
        static let project = "周末读书会", second = "线上分享", tag = "校对"
        static let date = Date(timeIntervalSince1970: 1_800_000_000)
        static let day = PlanPolicy.calendar.startOfDay(for: date)
        static let clock = Date(timeIntervalSince1970: 1_800_030_000)
        static let folder = OmniCatalog.Folder(id: "reading", name: project, parentID: nil)
        static let first = OmniCatalog.Project(id: "spring", name: second, folderID: folder.id)
        static let other = OmniCatalog.Project(id: "autumn", name: second, folderID: folder.id)
        static let catalog = OmniCatalog(folders: [folder], projects: [first, other], taskIDs: [], parents: [:],
                                         tags: [], plannedDates: [:], displayOnly: [])
        static let bad = ["", "  ", "行\n内", "标题\u{0}", String(repeating: "文", count: PlanPolicy.maxTitle + 1)]
        static let level = 1, total = 4
    }
    private typealias S = DataSet

    private func draft(_ items: [PlanItem] = [], at item: PlanItem? = nil, kind: PlanInsertion = .sibling,
                       version: UUID = UUID(), day: Date? = nil) throws -> InlineTaskDraft {
        let request = PlanCreationRequest(version: version, day: item?.planned ?? day,
                                          insertion: item.map { LocalInsertion(anchor: $0, kind: kind) })
        return try InlineTaskDraft.prepare(request, items: items, preferences: .init(), catalog: nil,
                                           enabled: false, pending: false)
    }

    @MainActor private func isolated(_ run: (PlanStore, URL) throws -> Void) throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: url) }
        try run(PlanStore(home: url), url)
    }

    @Test("回车接同级，Tab 连续缩进，反向 Tab 往上，再次打开核对完整关系")
    @MainActor func continuous() throws {
        try isolated { store, home in
            var row = try draft(version: store.generation, day: S.day)
            row.title = S.root
            row.note = S.note
            let root = try row.saveLocal(store: store, enabled: false)
            row = try draft(store.items, at: root, version: store.generation)
            #expect(row.canIndent && !row.canOutdent && row.title.isEmpty && row.note.isEmpty)
            try row.move(inward: true)
            row.title = S.child
            let child = try row.saveLocal(store: store, enabled: false)
            row = try draft(store.items, at: child, version: store.generation)
            row.title = S.leaf
            try row.move(inward: true)
            let leaf = try row.saveLocal(store: store, enabled: false)
            row = try draft(store.items, at: leaf, version: store.generation)
            row.title = S.leaf
            try row.move(inward: false)
            let sibling = try row.saveLocal(store: store, enabled: false)
            let restored = PlanStore(home: home)
            let tree = try LocalTaskTree(restored.items)
            #expect(restored.items.count == S.total && restored.issue == nil)
            #expect(tree.records[root.id]?.note == S.note)
            #expect(tree.records[child.id]?.localParentID == root.id)
            #expect(tree.records[leaf.id]?.localParentID == child.id)
            #expect(tree.records[sibling.id]?.localParentID == root.id)
            #expect(restored.items.allSatisfy { $0.planned == S.day })
        }
    }

    @Test("折叠或过滤后按可见行缩进，保存仍使用真实任务标识")
    func filtered() throws {
        let project = try PlanFacet.local(S.project), tag = try PlanFacet.local(S.tag)
        let root = PlanItem(title: S.root, project: project)
        let child = PlanItem(title: S.root, planned: S.day, project: project, tags: [tag], localParentID: root.id)
        var row = try draft([root, child], at: child, kind: .child)
        #expect(row.displayedDepth(below: .zero) == S.level)
        #expect(!row.canIndent && row.canOutdent && row.parent == child)
        row.title = S.leaf
        row.note = S.note
        row.due = S.date
        try row.move(inward: false)
        let result = try row.checkedLocal()
        #expect(result.localParentID == root.id && result.tags == child.tags)
        #expect(result.note == S.note && result.due == S.date && result.title == S.leaf)
        try row.move(inward: false)
        #expect(!row.canOutdent && row.parent == nil)
        #expect(throws: Problem.self) { try row.move(inward: false) }
        try row.move(inward: true)
        try row.move(inward: true)
        #expect(row.parent == child)
    }

    @Test("空标题、超限及重复标签不写入，重试保留输入")
    @MainActor func validation() throws {
        try isolated { store, _ in
            let version = store.generation
            var row = try draft(version: version)
            for bad in S.bad {
                row.title = bad
                #expect(throws: Problem.self) { try row.saveLocal(store: store, enabled: false) }
                #expect(row.title == bad)
            }
            row.title = S.child
            row.tagIDs = [S.tag, S.tag]
            #expect(throws: Problem.self) { try row.saveLocal(store: store, enabled: false) }
            row.tagIDs = []
            row.note = String(repeating: S.note, count: PlanPolicy.maxNote)
            #expect(throws: Problem.self) { try row.saveLocal(store: store, enabled: false) }
            #expect(store.generation == version && store.items.isEmpty)
        }
    }

    @Test("同一行只提交一次，磁盘被另一窗口修改时不覆盖")
    @MainActor func stale() throws {
        try isolated { store, home in
            var row = try draft(version: store.generation)
            row.title = S.root
            let root = try row.saveLocal(store: store, enabled: false)
            #expect(throws: Problem.self) { try row.saveLocal(store: store, enabled: false) }
            var next = try draft(store.items, at: root, version: store.generation)
            next.title = S.leaf
            let second = PlanStore(home: home)
            try second.save(PlanItem(title: S.child), replacing: nil)
            #expect(throws: Problem.self) { try next.saveLocal(store: store, enabled: false) }
            let names = Set(PlanStore(home: home).items.map(\.title))
            #expect(names == [S.root, S.child])
        }
    }

    @Test("新行可缩进到上方同项目分支，不借用其他项目、完成项或隐藏的上级")
    func initialIndent() throws {
        let root = PlanItem(title: S.root)
        let closed = PlanItem(title: S.child, status: .cancelled)
        let other = PlanItem(title: S.leaf, project: try PlanFacet.local(S.second))
        let child = PlanItem(title: S.child, localParentID: root.id)
        var row = try draft([root, closed, other, child])
        for invalid in [closed, other, child] {
            #expect(!row.permitsPrevious(invalid))
            #expect(throws: Problem.self) { try row.move(inward: true, previous: invalid) }
        }
        row.title = S.leaf
        try row.move(inward: true, previous: root)
        #expect(try row.checkedLocal().localParentID == root.id)
        try row.move(inward: false)
        #expect(try row.checkedLocal().localParentID == nil)
        #expect(row.permitsPrevious(root))
    }

    @Test("本机备注不随保存位置传出，同名项目按标识区分，切回保留时分")
    func switchOrigin() throws {
        let request = PlanCreationRequest(version: UUID(), day: S.day)
        var row = try InlineTaskDraft.prepare(request, items: [], preferences: .init(), catalog: S.catalog,
                                              enabled: true, pending: false)
        row.title = S.root
        row.note = S.note
        #expect(throws: Problem.self) { try row.switchOrigin() }
        #expect(!row.useOmni && row.note == S.note)
        row.note = ""
        try row.switchOrigin(now: S.date)
        try row.chooseProject(S.first.id)
        let first = row.projectLabel
        try row.chooseProject(S.other.id)
        #expect(first != row.projectLabel)
        let time = row.planned
        try row.switchOrigin(now: S.clock)
        try row.switchOrigin(now: S.clock)
        let actual = try row.checkedOmni()
        #expect(actual.values.planned == time && actual.values.projectID == S.other.id)
        #expect(actual.values.title == S.root)
    }

    @Test("最大层数处可接同级，不可再缩进")
    func depth() throws {
        var family = [PlanItem]()
        for _ in .zero..<PlanPolicy.maxDepth {
            family.append(PlanItem(title: S.root, localParentID: family.last?.id))
        }
        let deepest = try #require(family.last)
        var row = try draft(family, at: deepest)
        #expect(!row.canIndent)
        #expect(throws: Problem.self) { try row.move(inward: true) }
        #expect(throws: Problem.self) { try draft(family, at: deepest, kind: .child) }
        row.title = S.child
        #expect(try row.checkedLocal().localParentID == deepest.localParentID)
    }
}
