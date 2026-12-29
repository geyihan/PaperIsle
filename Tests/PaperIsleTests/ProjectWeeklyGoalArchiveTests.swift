import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目每周目标归档、变更冲突和授权")
struct ProjectWeeklyGoalArchiveTests {
    private typealias Policy = PlanArchivePolicy
    private typealias Remote = ActionFixture
    private struct Header: Decodable { let schema: Int }
    private enum F {
        static let monday = "2026-12-28"
        static let local = "本机练习", task = "练习进度", progress = "完成练习题"
        static let other = "新任务", external = "remote", empty = "empty"
        static let goal = 90, revised = 120
    }
    private let start: Date
    private let project: PlanFacet

    init() throws {
        start = try WeekPolicy.decode(F.monday)
        project = try PlanFacet.local(F.local)
    }

    private func isolated(_ body: (PlanStore, URL, URL, URL) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.save(PlanItem(title: F.task, project: project), replacing: nil)
        try await body(store, home, home.appending(path: Policy.file), home.appending(path: PlanGoalUpgradeBackup.file))
    }

    private func schema(_ bytes: Data) throws -> Int {
        try JSONDecoder().decode(Header.self, from: bytes).schema
    }

    @Test("进展旧档设置、修改、清除、重新设置目标，保留首次备份与原始任务")
    func roundTrip() async throws {
        try await isolated { store, home, file, backup in
            let task = try #require(store.items.first)
            let logged = try store.recordProgress(.init(item: task, version: store.generation),
                                                   summary: F.progress, next: "", omniEnabled: false)
            let original = try Data(contentsOf: file)
            #expect(try schema(original) == Policy.progressSchema)
            for minutes in [F.goal, F.revised, nil, F.goal] {
                let preview = try await store.weeklyGoals(start: start, omniEnabled: false)
                try store.setWeeklyGoal(project: project.id, minutes: minutes, snapshot: preview, omniEnabled: false)
                let disk = PlanStore(home: home)
                #expect(disk.issue == nil && disk.items == [logged])
                #expect(disk.preferences.weeklyProjectGoals?[project.id] == minutes)
                let expected = minutes == nil ? Policy.progressSchema : Policy.goalSchema
                #expect(try schema(Data(contentsOf: file)) == expected)
                #expect(try Data(contentsOf: backup) == original)
                let nextWeek = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
                let fresh = try await disk.weeklyGoals(start: nextWeek, omniEnabled: false)
                #expect(fresh.rows.first?.targetMinutes == minutes)
            }
        }
    }

    @Test("无备份写权限时保持原档与版本，拒绝无效值和范围外标识")
    func protectedBackup() async throws {
        try await isolated { store, _, file, backup in
            let before = try Data(contentsOf: file)
            let preview = try await store.weeklyGoals(start: start, omniEnabled: false)
            #expect(throws: Problem.self) {
                try store.setWeeklyGoal(project: project.id, minutes: Int.max, snapshot: preview, omniEnabled: false)
            }
            #expect(throws: Problem.self) {
                try store.setWeeklyGoal(project: F.external, minutes: F.goal, snapshot: preview, omniEnabled: false)
            }
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            #expect(throws: Problem.self) {
                try store.setWeeklyGoal(project: project.id, minutes: F.goal, snapshot: preview, omniEnabled: false)
            }
            #expect(store.generation == preview.version && store.preferences.weeklyProjectGoals == nil)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test("窗口版本或磁盘已变，不会覆盖最新数据或创建升级备份")
    func concurrent() async throws {
        try await isolated { store, home, file, backup in
            let first = try await store.weeklyGoals(start: start, omniEnabled: false)
            var preferences = store.preferences
            preferences.workScope = .init(excludedProjects: [project.id])
            try store.configure(preferences)
            let filtered = try await store.weeklyGoals(start: start, omniEnabled: false)
            #expect(filtered.rows.isEmpty)
            #expect(throws: Problem.self) {
                try store.setWeeklyGoal(project: project.id, minutes: F.goal, snapshot: first, omniEnabled: false)
            }
            try store.configure(.init())
            let current = try await store.weeklyGoals(start: start, omniEnabled: false)
            try PlanStore(home: home).save(PlanItem(title: F.other), replacing: nil)
            let latest = try Data(contentsOf: file)
            #expect(throws: Problem.self) {
                try store.setWeeklyGoal(project: project.id, minutes: F.goal, snapshot: current, omniEnabled: false)
            }
            #expect(try Data(contentsOf: file) == latest)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
        }
    }

    @Test("开启外部项目可设置空项目，同名项目独立，关闭和清理外部数据时不扩大权限")
    func remoteCleanup() async throws {
        try await isolated { store, home, file, backup in
            let remote = OmniPlanRecord(id: F.external, title: F.other, project: Remote.facet,
                                        tags: [], planned: nil, due: nil, completed: nil, status: .open)
            try store.mergeSnapshot(.init(items: [remote], catalog: Remote.catalog([Remote.item(F.external)])), links: [])
            let task = try #require(store.items.first { $0.origin == .omniFocus })
            _ = try store.recordProgress(.init(item: task, version: store.generation),
                                         summary: F.progress, next: "", omniEnabled: true)
            let before = try Data(contentsOf: file)
            #expect(try schema(before) == Policy.syncedProgressSchema)
            let offline = try await store.weeklyGoals(start: start, omniEnabled: false)
            #expect(offline.rows.map(\.id) == [project.id])
            for id in [Remote.facet.id, F.empty, project.id] {
                let preview = try await store.weeklyGoals(start: start, omniEnabled: true)
                #expect(Set(preview.rows.map(\.name)).count == preview.rows.count)
                #expect(throws: Problem.self) {
                    try store.setWeeklyGoal(project: id, minutes: F.goal, snapshot: preview, omniEnabled: false)
                }
                try store.setWeeklyGoal(project: id, minutes: F.goal, snapshot: preview, omniEnabled: true)
            }
            let reopened = PlanStore(home: home)
            #expect(reopened.issue == nil && reopened.preferences.weeklyProjectGoals?[F.empty] == F.goal)
            #expect(try schema(Data(contentsOf: file)) == Policy.syncedGoalSchema)
            #expect(try Data(contentsOf: backup) == before)
            #expect(try reopened.clearRemote())
            #expect(PlanStore(home: home).preferences.weeklyProjectGoals == [project.id: F.goal])
        }
    }

    @Test("取消仍可管理本机目标，删除或改组最后一项才释放目标")
    func lastLocalTask() async throws {
        try await isolated { store, home, _, _ in
            let first = try #require(store.items.first)
            let preview = try await store.weeklyGoals(start: start, omniEnabled: false)
            try store.setWeeklyGoal(project: project.id, minutes: F.goal, snapshot: preview, omniEnabled: false)
            let other = PlanItem(title: F.other, status: .cancelled, project: project)
            try store.save(other, replacing: nil)
            try store.remove(first)
            let cancelled = try await store.weeklyGoals(start: start, omniEnabled: false)
            #expect(cancelled.rows.first?.targetMinutes == F.goal && cancelled.rows.first?.actualSeconds == .zero)
            try store.remove(other)
            #expect(PlanStore(home: home).preferences.weeklyProjectGoals == nil)
            try store.save(first, replacing: nil)
            let renewed = try await store.weeklyGoals(start: start, omniEnabled: false)
            try store.setWeeklyGoal(project: project.id, minutes: F.goal, snapshot: renewed, omniEnabled: false)
            var moved = first
            moved.project = try .local(F.other)
            try store.save(moved, replacing: first)
            #expect(PlanStore(home: home).preferences.weeklyProjectGoals == nil)
        }
    }
}
