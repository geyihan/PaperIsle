import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("本机计划多级任务与连续创建")
struct LocalTaskTreeTests {
    private enum S {
        static let names = ["整理河岸手账", "核对图片", "补全日期"]
        static let path = "散步笔记", tag = "周末", other = "新建档案"
        static let folder = OmniCatalog.Folder(id: "walking", name: path, parentID: nil)
        static let project = OmniCatalog.Project(id: "photos", name: tag, folderID: folder.id)
        static let facet = PlanFacet(id: project.id, path: [path, tag])
        static let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [], parents: [:])
        static let day = PlanPolicy.calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        static let schema = "schema", items = "items", parent = "localParentID"
        static let remote = ["plan", "notes", "more"]
    }

    private func family(day: Date? = nil) -> [PlanItem] {
        var rows = [PlanItem]()
        for name in S.names {
            rows.append(PlanItem(title: name, planned: day, project: S.facet, localParentID: rows.last?.id))
        }
        return rows
    }

    @Test("直接从本机任务衔接同级和下级，不复制来源、备注、截止和完成记录")
    func creation() throws {
        var rows = family(day: S.day)
        rows[1].note = S.other
        rows[1].tags = [try PlanFacet.local(S.tag)]
        rows[1].key = EntryKey(library: UUID(), document: UUID())
        rows[1].due = S.day
        let anchor = rows[1]
        for kind in [PlanInsertion.child, .sibling] {
            let request = PlanCreationRequest(version: UUID(), day: S.day,
                                               insertion: LocalInsertion(anchor: anchor, kind: kind))
            let input = try request.resolve(items: rows, preferences: .init(), catalog: S.catalog, enabled: true)
            var form = input.local
            #expect(!input.useOmni && input.omni == nil)
            #expect(form.item.localParentID == (kind == .child ? anchor.id : rows[0].id))
            #expect(form.item.project == anchor.project && form.item.tags == anchor.tags)
            #expect(form.item.id != anchor.id && form.item.title.isEmpty && form.item.status == .todo)
            #expect(form.item.planned == S.day && form.item.original == nil && form.item.moves.isEmpty)
            #expect(form.item.key == nil && form.item.due == nil && form.item.note.isEmpty)
            form.item.title = S.other
            let next = try form.checked()
            try LocalTaskTree.check(rows + [next])
        }
        let root = try LocalTaskTree(rows).draft(nextTo: rows[0], insertion: .sibling)
        #expect(root.localParentID == nil)
    }

    @Test("源记录过期或关闭、跨来源和项目时拦截，不会退回到其他父任务")
    func stale() throws {
        var rows = family()
        let parent = rows[0]
        rows[0].status = .cancelled
        let tree = try LocalTaskTree(rows)
        #expect(throws: Problem.self) { try tree.draft(nextTo: parent, insertion: .child) }
        #expect(throws: Problem.self) { try tree.draft(nextTo: rows[0], insertion: .child) }
        #expect(throws: Problem.self) { try tree.draft(nextTo: rows[1], insertion: .sibling) }
        rows[0].project = try PlanFacet.local(S.other)
        #expect(throws: Problem.self) { try LocalTaskTree(rows) }
        rows[0].project = S.facet
        rows[0].origin = .omniFocus
        rows[0].remoteID = S.remote[0]
        #expect(throws: Problem.self) { try LocalTaskTree(rows) }
        var foreign = rows[1]
        foreign.origin = .markdown
        #expect(throws: Problem.self) { try foreign.validate() }
        #expect(throws: Problem.self) { try LocalTaskTree([foreign]) }
    }

    @Test("循环、悬空标识、重复标识和超限深度均提前拒绝")
    func invalid() throws {
        var rows = family()
        #expect(throws: Problem.self) { try LocalTaskTree(Array(rows.dropFirst())) }
        #expect(throws: Problem.self) { try LocalTaskTree(rows + rows) }
        rows[0].localParentID = rows[2].id
        #expect(throws: Problem.self) { try LocalTaskTree(rows) }
        rows[0].localParentID = rows[0].id
        #expect(throws: Problem.self) { try rows[0].validate() }
        var chain = [PlanItem]()
        for name in 1...PlanPolicy.maxDepth {
            chain.append(PlanItem(title: String(name), localParentID: chain.last?.id))
        }
        let tree = try LocalTaskTree(chain.reversed())
        let last = try #require(chain.last)
        #expect(tree.levels[last.id] == PlanPolicy.maxDepth)
        #expect(throws: Problem.self) { try tree.draft(nextTo: last, insertion: .child) }
        chain.append(PlanItem(title: S.other, localParentID: last.id))
        #expect(throws: Problem.self) { try LocalTaskTree(chain) }
    }

    @Test("移动整支任务时排除自身和全部后代，同时校验目标深度")
    func candidates() throws {
        let branch = family()
        var rows = branch
        for name in 1..<PlanPolicy.maxDepth {
            rows.append(PlanItem(title: String(name), project: S.facet, localParentID: name == 1 ? nil : rows.last?.id))
        }
        let tree = try LocalTaskTree(rows)
        let tip = try #require(rows.last)
        #expect(tree.path(to: branch[2].id) == S.names.joined(separator: PlanPolicy.separator))
        #expect(branch.allSatisfy { !tree.permits($0, for: branch[0]) })
        #expect(!tree.permits(tip, for: branch[1]))
        #expect(tree.permits(tip, for: branch[2]))
        #expect(tree.permits(rows[3], for: branch[0]))
    }

    @Test("本机三层大纲可折叠，日、周和未排期都保留独立任务数", arguments: [PlanScope.day, .week, .unscheduled])
    func calendar(_ scope: PlanScope) throws {
        let rows = family(day: scope == .unscheduled ? nil : S.day)
        let filter = PlanFilter(scope: scope, focus: S.day, source: .local)
        let page = try PlanProjection.make(items: rows.reversed(), preferences: .init(), filter: filter)
        let day = try #require(page.days.first(where: { !$0.items.isEmpty }))
        #expect(day.outline.rows.map(\.item) == rows)
        #expect(day.outline.rows.map(\.depth) == [0, 1, 2])
        #expect(day.outline.rows.map(\.childCount) == [1, 1, 0])
        #expect(day.outline.visible(collapsed: [rows[1].id]).map(\.item) == Array(rows.prefix(2)))
        #expect(day.outline.path(to: rows[2].id) == Set(rows.map(\.id)))
        #expect(day.items.count == rows.count && page.rows.count == rows.count)
    }

    @Test("改期和取消只影响可见位置，不删除下级、不使子任务进入另一项目")
    func separateDay() throws {
        var rows = family(day: S.day)
        rows[1].planned = nil
        let filter = PlanFilter(scope: .day, focus: S.day)
        let separate = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(separate.days.first?.outline.rows.map(\.depth) == [0, 0])
        rows[1].status = .cancelled
        let hidden = try PlanProjection.make(items: rows, preferences: .init(), filter: filter)
        #expect(hidden.days.first?.outline.rows.map(\.depth) == [0, 1])
        #expect(hidden.days.first?.outline.rows.map(\.item) == [rows[0], rows[2]])
    }

    @Test("甘特图和项目工作台同步层次，只有末级参与项目进度和可拖动改期")
    func projects() throws {
        let items = family(day: S.day)
        let index = try OmniProjectIndex(catalog: S.catalog, items: items.reversed(), sources: .all)
        let page = try index.page(selection: .folder(S.folder.id), scope: .all, collapsed: [], now: S.day)
        #expect(page.total == 1 && page.rows.map(\.depth) == [0, 1, 2])
        let timeline = try GanttProjection.make(items: items.reversed(), catalog: nil, preferences: .init(),
                                                 filter: PlanFilter(), interval: PlanFilter(focus: S.day).interval,
                                                 now: S.day)
        let project = try #require(timeline.projects.first)
        #expect(project.total == 1 && project.rows.map(\.depth) == [0, 1, 2])
        #expect(project.rows.map(\.canMove) == [false, false, true])
    }

    @Test("外部行新增同级及下级分别绑定正确上级，新建顶级不会沿用上次选择")
    func external() throws {
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: S.remote,
                                  parents: [S.remote[1]: S.remote[0], S.remote[2]: S.remote[1]],
                                  tags: [], plannedDates: [:], displayOnly: [])
        let items = S.remote.map { PlanItem(title: $0, origin: .omniFocus, remoteID: $0) }
        func draft(_ target: OmniEditTarget) throws -> OmniEditDraft {
            try OmniEditDraft(target: target, catalog: catalog, items: items, version: UUID())
        }
        let child = try draft(.child(items[2]))
        let sibling = try draft(.sibling(items[2]))
        let root = try draft(.create(project: nil))
        #expect(child.values.parentID == items[2].remoteID && child.id == nil)
        #expect(sibling.values.parentID == items[1].remoteID && sibling.id == nil)
        #expect(root.values.parentID == nil && root.id == nil)
        var edited = items[1]
        edited.title = S.other
        #expect(throws: Problem.self) { try draft(.sibling(edited)) }
    }

    @MainActor
    private func isolated(_ run: (PlanStore, URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try run(PlanStore(home: root), root, root.appending(path: PlanArchivePolicy.file))
    }

    private func schema(_ file: URL) throws -> Int {
        let decoded = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let record = try #require(decoded as? [String: Any])
        return try #require(record[S.schema] as? Int)
    }

    @MainActor @Test("旧格式兼容，多级写入重开后保留，同步与移除缓存保持本机关系")
    func persistence() throws {
        try isolated { store, home, file in
            let rows = family()
            try store.save(rows[0], replacing: nil)
            let before = try schema(file)
            #expect(before == PlanArchivePolicy.legacy)
            for row in rows.dropFirst() { try store.save(row, replacing: nil) }
            let nested = try schema(file)
            #expect(nested == PlanArchivePolicy.outlineSchema)
            let restored = PlanStore(home: home)
            #expect(restored.issue == nil && restored.items == rows)
            try restored.mergeSnapshot(.init(items: [], catalog: S.catalog), links: [])
            let linked = try schema(file)
            #expect(linked == PlanArchivePolicy.syncedOutlineSchema)
            let after = PlanStore(home: home)
            #expect(after.issue == nil && after.items == rows && after.catalog == S.catalog)
            try after.clearRemote()
            #expect(after.items == rows)
            try after.remove(rows[1])
            let promoted = try #require(after.items.first { $0.id == rows[2].id })
            #expect(promoted.localParentID == rows[0].id)
            try after.remove(rows[0])
            let legacy = try schema(file)
            #expect(legacy == PlanArchivePolicy.legacy)
            let again = PlanStore(home: home)
            #expect(again.items.count == 1 && again.items.first?.localParentID == nil)
        }
    }

    @MainActor @Test("移动保留下级和归属，闭环与跨项目写入失败保留上一次快照")
    func mutation() throws {
        try isolated { store, home, file in
            let rows = family()
            for row in rows { try store.save(row, replacing: nil) }
            let another = PlanItem(title: S.other, project: S.facet)
            try store.save(another, replacing: nil)
            var moved = rows[1]
            moved.localParentID = another.id
            try store.save(moved, replacing: rows[1])
            let version = store.generation
            let bytes = try Data(contentsOf: file)
            var cycle = another
            cycle.localParentID = rows[2].id
            #expect(throws: Problem.self) { try store.save(cycle, replacing: another) }
            var changed = another
            changed.project = nil
            #expect(throws: Problem.self) { try store.save(changed, replacing: another) }
            let current = try Data(contentsOf: file)
            #expect(current == bytes && version == store.generation)
            let restored = PlanStore(home: home)
            #expect(restored.items.contains(rows[2]) && restored.items.contains(moved))
        }
    }
}
