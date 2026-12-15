import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图全部手动隐藏项目")
struct GanttHiddenIndexTests {
    private typealias Index = GanttHiddenIndex
    private enum Sample {
        static let start = "2026-12-14", end = "2026-12-21", task = "整理书目"
        static let folder = OmniCatalog.Folder(id: "books", name: "书店", parentID: nil)
        static let active = PlanFacet(id: "main", path: [folder.name, "展台"])
        static let other = PlanFacet(id: "another", path: active.path)
        static let later = PlanFacet(id: "later", path: ["阅读会"])
        static let stale = PlanFacet(id: "stale", path: ["旧书目"])
        static let remote = "source", unknown = "unknown"
        static let moved = OmniCatalog.Project(id: active.id, name: "春季展览", folderID: folder.id)
        static let empty = OmniCatalog.Project(id: "empty", name: "新书", folderID: nil)
        static let directory = OmniCatalog(folders: [folder], projects: [moved, empty], taskIDs: [], parents: [:])
        static let whitespace = "  ", malformed = "bad/id", multiline = "展\n台", padding = "a", extra = 1
    }
    private typealias S = Sample
    private let day: Date, end: Date

    init() throws {
        day = try WeekPolicy.decode(S.start)
        end = try WeekPolicy.decode(S.end)
    }

    private func projects(_ items: [PlanItem], source: PlanOrigin? = nil) throws -> [GanttProjection.Project] {
        try GanttProjection.make(items: items, catalog: nil, preferences: .init(),
                                 filter: .init(focus: day, source: source),
                                 interval: .init(start: day, end: end), now: day).projects
    }

    @Test("手动隐藏按标识联结，跨期和被来源筛掉的已完成项目不标记本期自动隐藏")
    func scope() throws {
        let items = [
            PlanItem(title: S.task, status: .done, planned: day, completed: day, project: S.active),
            PlanItem(title: S.task, status: .done, planned: end, completed: end, project: S.later),
            PlanItem(title: S.task, planned: day, project: S.other),
            PlanItem(title: S.task, planned: day)
        ]
        let hidden: Set<String> = [S.active.id, S.later.id]
        let current = try projects(items)
        let index = try Index(items: items, catalog: nil, projects: current, hidden: hidden)
        #expect(Set(index.rows.map(\.id)) == hidden)
        let active = try #require(index.rows.first { $0.id == S.active.id })
        let later = try #require(index.rows.first { $0.id == S.later.id })
        #expect(active.status == .current && active.inPeriod && active.completed)
        #expect(later.status == .outside && !later.inPeriod && !later.completed)
        let filtered = try Index(items: items, catalog: nil, projects: projects(items, source: .omniFocus), hidden: hidden)
        #expect(filtered.rows.allSatisfy { $0.status == .outside && !$0.completed })
        #expect(try Index(items: items, catalog: nil, projects: current, hidden: []).rows.isEmpty)
    }

    @Test("同名项目保留独立行，按标识稳定排序，允许按路径和标识搜索")
    func namesakes() throws {
        let items = [S.active, S.other].map { PlanItem(title: S.task, planned: day, project: $0) }
        let ids = [S.active.id, S.other.id].sorted()
        let index = try Index(items: items, catalog: nil, projects: projects(items), hidden: Set(ids))
        #expect(index.rows.map(\.id) == ids)
        #expect(index.rows.allSatisfy { $0.title == S.active.fullName && $0.inPeriod && !$0.completed })
        #expect(try index.search(S.whitespace).map(\.id) == ids)
        #expect(try index.search(S.whitespace + S.folder.name).map(\.id) == ids)
        #expect(try index.search(S.active.id.uppercased()).map(\.id) == [S.active.id])
        #expect(try index.search(S.task).isEmpty)
    }

    @Test("目录覆盖本地旧路径并包含空项目，旧快照优先采用有效同步记录")
    func paths() throws {
        let saved = PlanItem(title: S.task, planned: day, project: S.active)
        let index = try Index(items: [saved], catalog: S.directory, projects: projects([saved]),
                              hidden: [S.active.id, S.empty.id])
        #expect(try index.search(S.active.name).isEmpty)
        let moved = try #require(try index.search(S.moved.name).first)
        #expect(moved.title == [S.folder.name, S.moved.name].joined(separator: PlanPolicy.separator))
        #expect(moved.id == S.active.id && moved.inPeriod)
        let empty = try #require(index.rows.first { $0.id == S.empty.id })
        #expect(empty.title == S.empty.name && empty.status == .outside)
        let live = PlanFacet(id: S.active.id, path: [S.moved.name])
        let synced = PlanItem(title: S.task, origin: .omniFocus, project: live, remoteID: S.remote)
        for items in [[saved, synced], [synced, saved]] {
            let legacy = try Index(items: items, catalog: nil, projects: [], hidden: [S.active.id])
            #expect(legacy.rows.first?.title == live.fullName)
        }
    }

    @Test("已失联、已取消及彻底消失的项目仍可按标识恢复，旧名称不可检索")
    func unavailable() throws {
        let items = [
            PlanItem(title: S.task, origin: .omniFocus, project: S.stale, remoteID: S.remote, missing: true),
            PlanItem(title: S.task, status: .cancelled, project: S.active),
            PlanItem(title: S.task, planned: day, project: S.later)
        ]
        let absent: Set<String> = [S.stale.id, S.active.id, S.unknown]
        let index = try Index(items: items, catalog: nil, projects: projects(items), hidden: absent.union([S.later.id]))
        let rows = index.rows.filter { $0.status == .unavailable }
        #expect(Set(rows.map(\.id)) == absent)
        #expect(rows.allSatisfy { !$0.title.isEmpty && !$0.inPeriod && !$0.completed })
        #expect(try index.search(S.stale.name).isEmpty)
        #expect(try index.search(S.active.name).isEmpty)
        #expect(try index.search(S.unknown).map(\.id) == [S.unknown])
        #expect(index.rows.first { $0.id == S.later.id }?.inPeriod == true)
    }

    @Test("非法标识、超量、重复项目与无效搜索词不产生部分结果")
    func invalid() throws {
        let item = PlanItem(title: S.task, planned: day, project: S.active)
        let groups = try projects([item])
        let hidden: Set<String> = [S.active.id]
        for id in [S.malformed, GanttProjection.unassignedKey(for: .local),
                   GanttProjection.unassignedKey(for: .omniFocus)] {
            #expect(throws: Problem.self) { try Index(items: [], catalog: nil, projects: [], hidden: [id]) }
        }
        let excess = Set((Int.zero...PlanPolicy.maxPreferences).map { String($0) })
        #expect(throws: Problem.self) { try Index(items: [], catalog: nil, projects: [], hidden: excess) }
        let oversized = Array(repeating: item, count: PlanPolicy.maxItems + S.extra)
        #expect(throws: Problem.self) { try Index(items: oversized, catalog: nil, projects: [], hidden: hidden) }
        #expect(throws: Problem.self) { try Index(items: [item], catalog: nil, projects: groups + groups, hidden: hidden) }
        let index = try Index(items: [item], catalog: nil, projects: groups, hidden: hidden)
        let limit = String(repeating: S.padding, count: PlannerLayout.filterLimit)
        #expect(try index.search(limit).isEmpty)
        #expect(throws: Problem.self) { try index.search(limit + S.padding) }
        #expect(throws: Problem.self) { try index.search(S.multiline) }
    }

    @Test("取消后构建和空词搜索均不返回结果")
    func cancellation() async throws {
        let build = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Index(items: [], catalog: nil, projects: [], hidden: [])
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        let index = try Index(items: [], catalog: nil, projects: [], hidden: [S.unknown])
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.search(S.whitespace)
        }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}
