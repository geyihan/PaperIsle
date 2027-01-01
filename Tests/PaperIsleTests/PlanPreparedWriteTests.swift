import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("本机计划后台准备与提交", .serialized)
struct PlanPreparedWriteTests {
    private typealias Policy = PlanArchivePolicy
    private enum Sample {
        static let first = "读书安排", second = "整理笔记", project = "合成资料"
        static let heading = "已核对", changed = "补充说明", external = "另一个窗口"
        static let replacement = Data("外部新文件".utf8)
        static let backupFiles = [
            PlanGoalUpgradeBackup.file, PlanProgressUpgradeBackup.file, PlanPinUpgradeBackup.file,
            PlanSessionUpgradeBackup.file, MaterialUpgradeBackup.file, PlanUpgradeBackup.file,
            PlanHeadingUpgradeBackup.file
        ]
    }

    private func fixture(_ run: (PlanStore, PlanWriteQueue, PlanItem, URL) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let lane = PlanWriteQueue()
        let store = PlanStore(home: home, writes: lane)
        let item = PlanItem(title: Sample.first, project: try .local(Sample.project))
        try await store.saveFromUI(item, replacing: nil, version: store.generation)
        try await run(store, lane, item, home.appending(path: Policy.file))
        #expect(!lane.busy)
    }

    @Test("连续勾选不同任务合并到最新档案，拒绝重复提交旧实例")
    func consecutiveEdits() async throws {
        try await fixture { store, lane, first, _ in
            let second = PlanItem(title: Sample.second)
            try await store.saveFromUI(second, replacing: nil, version: store.generation)
            let done = try PlanWorkflow.updating(first, status: .done)
            let started = try PlanWorkflow.updating(second, status: .doing)
            let one = Task { @MainActor in
                try await store.saveFromUI(done, replacing: first) { #expect(lane.busy) }
            }
            let two = Task { @MainActor in
                try await store.saveFromUI(started, replacing: second) { #expect(lane.busy) }
            }
            try await one.value
            try await two.value
            #expect(store.items == [started, done])
            let version = store.generation
            await #expect(throws: Problem.self) { try await store.saveFromUI(done, replacing: first) }
            #expect(store.generation == version)
            #expect(PlanStore(home: store.reportHome).items == store.items)
        }
    }

    @Test("批量完成按同一版选区提交，重复项和选区变化都不能部分生效")
    func boardBatch() async throws {
        try await fixture { store, _, first, file in
            let second = PlanItem(title: Sample.second)
            try store.save(second, replacing: nil)
            let version = store.generation, original = try Data(contentsOf: file)
            await #expect(throws: Problem.self) {
                try await store.completeFromBoard([first, first], version: version) {}
            }
            await #expect(throws: Problem.self) {
                try await store.completeFromBoard([first, second], version: version) { throw TaskBoardPolicy.stale }
            }
            #expect(store.generation == version && store.items == [second, first])
            #expect(try Data(contentsOf: file) == original)
            try await store.completeFromBoard([first, second], version: version) {}
            let reopened = PlanStore(home: store.reportHome)
            #expect(reopened.items.map(\.id) == [second.id, first.id])
            #expect(reopened.items.allSatisfy { $0.status == .done && $0.completed != nil })
        }
    }

    @Test("在确认之前取消或撤销授权，不发布内存版本，不遗留临时文件")
    func cancelledCommit() async throws {
        try await fixture { store, _, first, file in
            let version = store.generation, before = try Data(contentsOf: file)
            let done = try PlanWorkflow.updating(first, status: .done)
            let operation = Task { @MainActor in
                try await store.saveFromUI(done, replacing: first) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            await #expect(throws: CancellationError.self) { try await operation.value }
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(done, replacing: first) { throw Policy.stale }
            }
            #expect(store.items == [first] && store.generation == version)
            #expect(try Data(contentsOf: file) == before)
            let files = try FileManager.default.contentsOfDirectory(atPath: store.reportHome.path)
            #expect(files == [Policy.file])
            try await store.saveFromUI(done, replacing: first)
            #expect(PlanStore(home: store.reportHome).items == [done])
        }
    }

    @Test("旧版本编辑和程序外写入均不能被后台准备的内容覆盖")
    func staleCommit() async throws {
        try await fixture { store, _, first, file in
            let initial = store.generation
            var revised = first
            revised.note = Sample.changed
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(revised, replacing: first)
            }
            try await store.saveFromUI(revised, replacing: first, version: initial)
            let version = store.generation
            let done = try PlanWorkflow.updating(revised, status: .done)
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(done, replacing: revised, version: initial)
            }
            let alternate = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: alternate) }
            let external = PlanItem(title: Sample.external)
            try PlanStore(home: alternate).save(external, replacing: nil)
            let newer = try Data(contentsOf: alternate.appending(path: Policy.file))
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(done, replacing: revised) { try newer.write(to: file, options: .atomic) }
            }
            #expect(store.items == [revised] && store.generation == version)
            #expect(try Data(contentsOf: file) == newer)
            store.reload()
            #expect(store.items == [external])
        }
    }

    @Test("保存失败恢复同步策略，不因窗口切换留下暂停状态")
    func activityAfterError() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var transitions = [Bool]()
        weak var observed: WorkspacePlanner?
        let planner = WorkspacePlanner(home: home, read: { _ in throw CancellationError() },
                                       canAccess: { false }, writeActivity: {
            if let observed {
                transitions.append(observed.blocked(panel: nil, inProgress: false))
            }
        })
        observed = planner
        let store = planner.plans
        await #expect(throws: Problem.self) {
            try await store.saveFromUI(PlanItem(title: Sample.first), replacing: nil, version: store.generation) {
                #expect(planner.blocked(panel: nil, inProgress: false))
                throw Policy.stale
            }
        }
        #expect(transitions == [true, false])
        #expect(!planner.blocked(panel: nil, inProgress: false))
        #expect(store.items.isEmpty)
    }

    @Test("临时文件被外部换件或原位改写后拒绝覆盖现有计划", arguments: [false, true])
    func changedStage(atomic: Bool) async throws {
        try await fixture { store, _, first, file in
            let version = store.generation, original = try Data(contentsOf: file)
            let done = try PlanWorkflow.updating(first, status: .done)
            let home = store.reportHome
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(done, replacing: first) {
                    let names = try FileManager.default.contentsOfDirectory(atPath: home.path)
                    let target = try #require(names.first { $0 != Policy.file })
                    try Sample.replacement.write(to: home.appending(path: target), options: atomic ? .atomic : [])
                }
            }
            #expect(store.items == [first] && store.generation == version)
            #expect(try Data(contentsOf: file) == original)
            let other = try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0 != Policy.file }
            if atomic {
                let name = try #require(other.first)
                #expect(try Data(contentsOf: home.appending(path: name)) == Sample.replacement)
            } else {
                #expect(other.isEmpty)
            }
        }
    }

    @Test("首次跨级写入逐档保留原始字节，已存在的备份不覆盖")
    func allUpgrades() async throws {
        try await fixture { store, _, first, file in
            let original = try Data(contentsOf: file)
            let create = ProjectHeadings.Edit.create(Sample.heading, member: first.reviewIdentity)
            try await store.editHeadingFromUI(create, for: first, version: store.generation, omniEnabled: false)
            let saved = PlanStore(home: store.reportHome)
            let section = try #require(saved.preferences.projectHeadings?.heading(for: first))
            #expect(section.title == Sample.heading)
            try await store.editHeadingFromUI(.delete(section.id), for: first, version: store.generation, omniEnabled: false)
            var changed = first
            changed.note = Sample.changed
            try await store.saveFromUI(changed, replacing: first, version: store.generation)
            try await store.editHeadingFromUI(create, for: changed, version: store.generation, omniEnabled: false)
            for name in Sample.backupFiles {
                #expect(try Data(contentsOf: store.reportHome.appending(path: name)) == original)
            }
            #expect(PlanStore(home: store.reportHome).items == [changed])
        }
    }
}
