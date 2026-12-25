import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("工作区计划中心状态")
struct WorkspacePlannerTests {
    private enum Fixture {
        static let task = "核对计划归档"
        static let library = "临时资料库"
        static let permissions = 0o700
    }

    private func isolated(_ run: (URL) throws -> Void) throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: Fixture.permissions])
        defer { try? files.removeItem(at: home) }
        try run(home)
    }

    private func planner(at home: URL) -> WorkspacePlanner {
        WorkspacePlanner(home: home, read: { _ in
            Issue.record("计划中心状态切换不应直接启动自动化读取")
            throw CancellationError()
        }, canAccess: { false })
    }

    @Test("首次使用时才读取计划归档，反复开关计划中心仍共享同一组服务")
    func lazyArchiveAndStableServices() throws {
        try isolated { home in
            let state = planner(at: home)
            let refresh = state.omniRefresh
            let writes = state.omniWrites
            let item = PlanItem(title: Fixture.task)
            // Constructing the refresh controller must not snapshot the archive.
            try PlanStore(home: home).save(item, replacing: nil)
            let store = state.plans
            let transfer = state.taskTransfer
            #expect(store.issue == nil)
            #expect(store.items.map(\.id) == [item.id])
            #expect(state.taskLinks === store.taskLinks)
            for visible in [true, false, true] {
                state.visible = visible
                state.editing = visible
                #expect(state.plans === store)
                #expect(state.taskLinks === store.taskLinks)
                #expect(state.omniRefresh === refresh)
                #expect(state.omniWrites === writes)
                #expect(state.taskTransfer === transfer)
            }
        }
    }

    @Test("前台需窗口可见且应用活跃，带种子的入口、任务关联和编辑期间阻止同步")
    func foregroundAndBlocking() throws {
        try isolated { home in
            let state = planner(at: home)
            let seed = PlanItem(title: Fixture.task)
            let doc = Document(title: Fixture.task, body: "")
            let library = Library(id: UUID(), name: Fixture.library, revision: UUID(), root: home, documents: [doc])
            let links = Panel.taskLinks(Entry(library: library, mode: .local, doc: doc), nil)
            #expect(!state.visible)
            #expect(!state.editing)
            for visible in [false, true] {
                state.visible = visible
                #expect(!state.foreground(applicationActive: false))
                #expect(state.foreground(applicationActive: true) == visible)
                #expect(!state.blocked(panel: nil, inProgress: false))
                #expect(!state.blocked(panel: .planner(nil), inProgress: false))
                #expect(state.blocked(panel: .planner(seed), inProgress: false) == !visible)
                #expect(state.blocked(panel: links, inProgress: false))
                #expect(state.blocked(panel: nil, inProgress: true))
                state.editing = true
                #expect(state.blocked(panel: .planner(nil), inProgress: false))
                state.editing = false
            }
        }
    }

    @Test("已创建的任务传递和刷新服务不反向持有计划状态")
    func releasesPlanner() throws {
        try isolated { home in
            weak var owner: WorkspacePlanner?
            weak var transfer: TaskTransfer?
            weak var refresh: OmniRefreshController?
            do {
                let state = planner(at: home)
                owner = state
                transfer = state.taskTransfer
                refresh = state.omniRefresh
                #expect(state.taskLinks === state.plans.taskLinks)
            }
            #expect(owner == nil)
            #expect(transfer == nil)
            #expect(refresh == nil)
        }
    }
}
