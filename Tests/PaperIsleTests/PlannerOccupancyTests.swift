import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("排期共用时段索引")
struct PlannerOccupancyTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let begin = 9, hour = PlanClock.minutesPerHour
        static let period = DayTimelineLayout.minBlockMinutes
        static let queryCount = 16
        static let task = "练习"
    }
    private let day: Date
    init() throws { day = try WeekPolicy.decode(Sample.monday) }

    private func time(_ offset: Int) throws -> Date {
        let start = try #require(PlanClock(hour: Sample.begin, minute: .zero).exactDate(on: day))
        return start.addingTimeInterval(TimeInterval(Sample.period * offset) * GanttSlotPlan.secondsPerMinute)
    }

    @Test("相交判定与逐项遍历一致，过滤自身、首段镜像、浮动日期和完成记录")
    func denseOverlaps() throws {
        let source = PlanItem(title: Sample.task, planned: day)
        var tasks = [source, PlanItem(title: Sample.task, status: .done, planned: day, completed: day,
                                      plannedClock: .init(hour: Sample.begin, minute: .zero))]
        var spans = [UUID: [DateInterval]]()
        for start in .zero..<Sample.queryCount {
            let length = Sample.queryCount - start
            let clock = try #require(PlanClock(date: time(start), in: .current))
            let task = PlanItem(title: Sample.task, planned: day, plannedClock: clock, estimatedMinutes: length * Sample.period)
            tasks.append(task)
            spans[task.id] = [DateInterval(start: try time(start), end: try time(start + length))]
        }
        var split = PlanItem(title: Sample.task, estimatedMinutes: Sample.hour)
        let first = PlanSchedulePart(day: day, clock: .init(hour: Sample.begin, minute: .zero), minutes: Sample.period)
        let second = PlanSchedulePart(day: day, clock: .init(hour: Sample.begin + 1, minute: .zero), minutes: Sample.period)
        try split.setScheduleParts([first, second])
        tasks.append(split)
        spans[split.id] = try [first.interval(), second.interval()]
        let index = try PlannerOccupancy(occupied: tasks, settings: .init(), catalog: nil)
        #expect(index.intervals(for: split.id) == spans[split.id])
        #expect(index.intervals(for: source.id).isEmpty)
        for item in tasks {
            for position in .zero...Sample.queryCount {
                let target = DateInterval(start: try time(position), end: try time(position + 1))
                var expected = [UUID: [DateInterval]]()
                for (id, blocks) in spans where id != item.id {
                    for block in blocks where block.start < target.end && block.end > target.start {
                        expected[id, default: []].append(DateInterval(start: max(block.start, target.start),
                                                                      end: min(block.end, target.end)))
                    }
                }
                #expect(try index.overlaps(for: [target], excluding: item.id) == expected)
                let earliest = try index.firstOverlap(for: target, excluding: item.id)
                #expect(earliest?.start == expected.values.flatMap { $0 }.map(\.start).min())
            }
        }
    }

    @Test("有限范围的边界相接不会产生冲突，异常输入拒绝")
    func boundaries() throws {
        let item = PlanItem(title: Sample.task, planned: day, plannedClock: .init(hour: Sample.begin, minute: .zero),
                            estimatedMinutes: Sample.hour)
        let start = try time(.zero), middle = try time(1), end = try time(2)
        let window = DateInterval(start: middle, end: end)
        let id = UUID()
        let index = try PlannerOccupancy(occupied: [item], settings: .init(), catalog: nil, range: window)
        #expect(try index.firstOverlap(for: DateInterval(start: start, end: middle), excluding: id) == nil)
        #expect(try index.firstOverlap(for: DateInterval(start: start, end: end), excluding: id) == window)
        #expect(try index.firstOverlap(for: window, excluding: item.id) == nil)
        #expect(throws: Problem.self) { try index.overlaps(for: [window, window], excluding: id) }
        #expect(throws: Problem.self) { try index.firstOverlap(for: .init(start: start, end: start), excluding: id) }
        #expect(throws: Problem.self) { try PlannerOccupancy(occupied: [item, item], settings: .init(), catalog: nil) }
    }
}

@MainActor
@Suite("批量排期落盘与撤销")
struct SmartBatchCommitTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let hour = PlanClock.minutesPerHour
        static let task = "学习笔记", other = "整理计划"
        static let actual: TimeInterval = 67
    }

    private func exercise(linked: Bool = false, damagedCalendar: Bool = false,
                          _ check: (PlanStore, SmartBatchPlan, SmartBatchPlan, UUID, Date) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PlanStore(home: root)
        let day = try WeekPolicy.decode(Sample.monday)
        let first = PlanItem(title: Sample.task, estimatedMinutes: Sample.hour)
        try store.save(first, replacing: nil)
        let original = try #require(store.items.first)
        let span = PlanWorkSpan(start: day.addingTimeInterval(-Sample.actual), end: day)
        let entry = PlanWorkSession(kind: .manual, spans: [span])
        try store.recordWork(entry, for: original, version: store.generation)
        let second = PlanItem(title: Sample.other, estimatedMinutes: Sample.hour)
        try store.save(second, replacing: nil)
        if linked {
            let edge = PlanDependency(predecessorID: first.id, successorID: second.id)
            try store.saveDependencies([edge], version: store.generation)
        }
        if damagedCalendar {
            let file = root.appending(path: CalendarSyncStore.Rule.file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        let request = SmartBatchRequest(day: day, version: store.generation, selected: Set(store.items.map(\.id)),
                                        minutes: [first.id: DayTimelineLayout.minBlockMinutes])
        func preview() throws -> SmartBatchPlan {
            try SmartBatchPlan(request: request, now: day, feed: .init(status: .ready), enabled: !damagedCalendar,
                               readable: !damagedCalendar, items: store.items, catalog: nil, preferences: store.preferences,
                               dependencies: store.dependencies, archive: .init(home: root))
        }
        try check(store, preview(), preview(), UUID(), day)
    }

    @Test("批量写入只改时间，撤销逐项恢复历史、原估时与秒级投入")
    func undo() throws {
        try exercise { store, preview, fresh, revision, now in
            let before = store.items
            let count = try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
            #expect(count == before.count)
            let undo = try #require(store.smartBatchUndo)
            let committed = store.items
            #expect(committed.allSatisfy { $0.plannedClock != nil })
            #expect(committed.map(\.workLog) == before.map(\.workLog))
            #expect(committed.map(\.estimatedMinutes) == before.map(\.estimatedMinutes))
            #expect(committed.first(where: { $0.workLog != nil })?.scheduledPartMinutes == DayTimelineLayout.minBlockMinutes)
            #expect(PlanStore(home: store.reportHome).items == committed)
            #expect(throws: Problem.self) { try store.undoSmartBatch(undo, calendarRevision: UUID()) }
            #expect(store.items == committed)
            try store.undoSmartBatch(undo, calendarRevision: revision)
            #expect(store.items == before)
            #expect(PlanStore(home: store.reportHome).items == before)
            #expect(store.smartBatchUndo == nil)
            #expect(throws: Problem.self) { try store.undoSmartBatch(undo, calendarRevision: revision) }
        }
    }

    @Test("预览后补录用时使整批失效，旧排期不能覆盖补录")
    func revised() throws {
        try exercise { store, preview, fresh, revision, now in
            let task = try #require(store.items.first)
            let span = PlanWorkSpan(start: now, end: now.addingTimeInterval(Sample.actual))
            let entry = PlanWorkSession(kind: .manual, spans: [span])
            try store.recordWork(entry, for: task, version: store.generation)
            let current = store.items
            #expect(throws: Problem.self) {
                try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
            }
            #expect(store.items == current)
            #expect(PlanStore(home: store.reportHome).items == current)
            #expect(store.smartBatchUndo == nil)
        }
    }

    @Test("其他实例改写同值日历回执，未刷新的窗口也不能提交或撤销", arguments: [false, true])
    func receiptChanged(afterCommit: Bool) throws {
        try exercise { store, preview, fresh, revision, now in
            if afterCommit {
                _ = try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
            }
            let current = store.items, version = store.generation
            let calendar = CalendarSyncStore(home: store.reportHome)
            let original = try calendar.read()
            let changed = try calendar.withExclusiveSync { try calendar.save(original.value, replacing: original) }
            #expect(changed != original && changed.value == original.value)
            if afterCommit {
                let undo = try #require(store.smartBatchUndo)
                #expect(throws: Problem.self) { try store.undoSmartBatch(undo, calendarRevision: revision) }
            } else {
                #expect(throws: Problem.self) {
                    try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
                }
            }
            #expect(store.generation == version && store.items == current)
            #expect(PlanStore(home: store.reportHome).items == current)
            #expect(try calendar.read() == changed)
        }
    }

    @Test("单独修改依赖间隔后不能撤销为旧排期")
    func lagChanged() throws {
        try exercise(linked: true) { store, preview, fresh, revision, now in
            _ = try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
            let undo = try #require(store.smartBatchUndo)
            let current = store.items, version = store.generation
            let edge = try #require(store.dependencies.first)
            let archive = GanttLagArchive(home: store.reportHome)
            let original = try archive.read(version: version, items: current, dependencies: store.dependencies)
            let changed = try archive.set(GanttLagPolicy.followingDay, edge: edge, replacing: original, store: store)
            #expect(store.generation == version)
            #expect(throws: Problem.self) { try store.undoSmartBatch(undo, calendarRevision: revision) }
            #expect(PlanStore(home: store.reportHome).items == current)
            try archive.check(changed)
        }
    }

    @Test("关闭日历且关联文件不可读时允许本机排期，不提供无法核验的撤销")
    func localOnly() throws {
        try exercise(damagedCalendar: true) { store, preview, fresh, revision, now in
            let original = store.items
            #expect(!preview.usedCalendar && preview.receipts == nil)
            let count = try store.commitSmartBatch(preview, refreshed: fresh, calendarRevision: revision, now: now)
            #expect(count == original.count && store.items != original)
            #expect(store.items.map(\.workLog) == original.map(\.workLog))
            #expect(store.smartBatchUndo == nil)
        }
    }
}
