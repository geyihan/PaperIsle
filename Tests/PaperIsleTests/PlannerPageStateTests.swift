import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("计划中心页面状态")
struct PlannerPageStateTests {
    private func home() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString,
                                                         directoryHint: .isDirectory)
    }

    @Test("状态往返并按工作区文件隔离")
    func roundTripAndScope() throws {
        let first = home(), second = home()
        let store = PlannerPageStateStore(home: first)
        let focus = PlanPolicy.calendar.startOfDay(for: .now)
        let state = PlannerPageStateStore.State(
            section: .taskBoard,
            board: .init(period: .init(TaskBoardPeriod(unit: .week, focus: focus,
                                                       subset: .doing)),
                         query: "搜索", top: [.init(lane: TaskBoardLane.doing.rawValue, id: UUID())]),
            quadrants: .init(period: nil, query: "象限", railQuery: "未分级",
                             selected: PlanQuadrant.q3.rawValue, railOpen: true, positions: []))
        store.save(state)
        let loaded = try #require(store.load())
        #expect(loaded == state)
        #expect(loaded.board?.period.resolve()?.subset == .doing)
        #expect(PlannerPageStateStore(home: second).load() == nil)
    }

    @Test("损坏数据、错误 schema 和非法枚举被丢弃")
    func rejectsInvalidPayload() throws {
        let root = home(), store = PlannerPageStateStore(home: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = try LocalArchiveFile<PlannerPageStateStore.ArchivePolicy>(home: root)
        try archive.publish(Data("{".utf8), replacing: nil)
        #expect(store.load() == nil)

        let invalid = PlannerPageStateStore.State(section: .calendar, board: nil, quadrants: nil,
                                                  schema: PlannerPageStateStore.Policy.schema + 1)
        let data = try JSONEncoder().encode(invalid)
        try archive.publish(data, replacing: try archive.read())
        #expect(store.load() == nil)

        let period = PlannerPageStateStore.Period(unit: "invalid", focus: .now,
                                                  subset: TaskBoardPeriod.Subset.period.rawValue)
        let bad = PlannerPageStateStore.State(
            section: .calendar,
            board: .init(period: period, query: "", top: []),
            quadrants: nil)
        try archive.publish(try JSONEncoder().encode(bad), replacing: try archive.read())
        #expect(store.load() == nil)

        let duplicateLane = PlannerPageStateStore.State(
            section: .taskBoard,
            board: .init(period: .init(TaskBoardPeriod()), query: "",
                         top: [.init(lane: TaskBoardLane.doing.rawValue, id: UUID()),
                               .init(lane: TaskBoardLane.doing.rawValue, id: UUID())]),
            quadrants: nil)
        try archive.publish(try JSONEncoder().encode(duplicateLane), replacing: try archive.read())
        #expect(store.load() == nil)
    }

    @Test("周期恢复会重建可验证的看板周期")
    func periodRebuild() throws {
        let focus = PlanPolicy.calendar.startOfDay(for: .now)
        let value = PlannerPageStateStore.Period(
            TaskBoardPeriod(unit: .month, focus: focus, subset: .unscheduled))
        let resolved = try #require(value.resolve())
        #expect(resolved.unit == .month)
        #expect(resolved.subset == .unscheduled)
        #expect(resolved.focus == focus)
        #expect(throws: Never.self) { try resolved.validate() }
    }
}
