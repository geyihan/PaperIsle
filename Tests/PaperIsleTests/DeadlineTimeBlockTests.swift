import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("时间块截止日与截止时刻")
struct DeadlineTimeBlockTests {
    private enum Sample {
        static let day = "2026-12-28"
        static let title = "学习笔记"
        static let clock = PlanClock(hour: 15, minute: 30)
        static let minutes = PlanCapacitySettings.defaultBlock
        static let reason = "课程顺延"
        static let afternoon = PlanClock(hour: 17, minute: .zero)
        static let morning = PlanClock(hour: 9, minute: .zero)
    }

    private func isolated(_ body: (PlanStore, Date) throws -> Void) throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        try body(PlanStore(home: home), WeekPolicy.decode(Sample.day))
    }

    @Test("本地和 Markdown 的全天截止日可排到当天下午，不能排到次日，撤销后恢复未排期",
          arguments: [PlanOrigin.local, .markdown])
    func civilDeadline(_ origin: PlanOrigin) throws {
        try isolated { store, day in
            var task = PlanItem(title: Sample.title, origin: origin, due: day)
            if origin == .markdown {
                task.key = .init(library: UUID(), document: UUID())
                task.markdown = .init(line: 1, text: Sample.title, heading: nil)
            }
            try store.save(task, replacing: nil)
            let saved = try #require(store.items.first)
            let version = store.generation
            let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day))
            #expect(throws: Problem.self) {
                _ = try store.updateTimeBlock(saved, day: next, clock: Sample.clock, estimatedMinutes: Sample.minutes,
                                              reason: "", version: version)
            }
            let undo = try store.updateTimeBlock(saved, day: day, clock: Sample.clock,
                                                 estimatedMinutes: Sample.minutes, reason: "", version: version)
            let scheduled = try #require(store.items.first)
            #expect(scheduled.planned == day && scheduled.due == day)
            #expect(scheduled.plannedClock == Sample.clock && scheduled.estimatedMinutes == Sample.minutes)
            try store.undoQuickMove(undo)
            #expect(store.items == [saved])
        }
    }

    @Test("OmniFocus 零点截止精确到时刻，跨过零点的排期被拒绝")
    func remoteDeadline() throws {
        try isolated { store, day in
            let record = OmniPlanRecord(id: "deadline", title: Sample.title, project: nil, tags: [],
                                        planned: day, due: day, completed: nil, status: .open)
            try store.merge([record], links: [])
            let saved = try #require(store.items.first)
            let version = store.generation
            #expect(throws: Problem.self) {
                _ = try store.updateTimeBlock(saved, day: day, clock: Sample.clock, estimatedMinutes: nil,
                                              reason: "", version: version)
            }
            #expect(store.generation == version && store.items == [saved])
        }
    }

    @Test("关闭外部扩展时，本机副本仍受上级截止限制，校验不显示缓存中的上级信息")
    func retainedHierarchy() throws {
        try isolated { store, start in
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let group = OmniPlanRecord(id: "study", title: "课程", project: nil, tags: [],
                                       planned: nil, due: start, completed: nil, status: .open)
            let lesson = OmniPlanRecord(id: "lesson", title: Sample.title, project: nil, tags: [],
                                        planned: start, due: nil, completed: nil, status: .open)
            let cache = OmniCatalog(folders: [], projects: [], taskIDs: [group.id, lesson.id],
                                    parents: [lesson.id: group.id])
            try store.mergeSnapshot(.init(items: [group, lesson], catalog: cache), links: [], at: start)
            let item = try #require(store.items.first { $0.remoteID == lesson.id })
            let changes = [item.id: next]
            let board = try WeekSchedule(items: store.items, start: start, constraintCatalog: store.catalog)
            let page = try board.preview(.init(changes: changes))
            #expect(page.conflicts == [item.id])
            #expect(page.changed.first?.due == nil)
            let capacity = try MoveCapacity(items: store.items, changes: changes, constraintCatalog: store.catalog)
            #expect(capacity.conflictCount == 1)
            let before = store.generation
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: changes, reason: Sample.reason, version: before)
            }
            #expect(store.generation == before && store.items.contains(item) && store.weeks.isEmpty)
        }
    }

    @Test("子任务继承更精确的父任务截止时间，非法输入与重复记录不会绕过校验")
    func inheritedAndInvalidInputs() throws {
        let day = try WeekPolicy.decode(Sample.day)
        let instant = try #require(Sample.clock.exactDate(on: day))
        let parent = PlanItem(title: Sample.title, due: instant)
        let task = PlanItem(title: Sample.title, due: day, localParentID: parent.id)
        let bounds = try GanttDateBounds.timeBlock(for: task, items: [task, parent], catalog: nil)
        try bounds.validateTimeBlock(for: task, day: day, clock: Sample.clock)
        let late = PlanClock(hour: Sample.clock.hour, minute: Sample.clock.minute + 1)
        #expect(throws: Problem.self) { try bounds.validateTimeBlock(for: task, day: day, clock: late) }
        #expect(throws: Problem.self) {
            try bounds.validateTimeBlock(for: task, day: day, clock: .init(hour: .max, minute: .zero))
        }
        #expect(throws: Problem.self) {
            try bounds.validateTimeBlock(for: task, day: Date(timeIntervalSince1970: .nan), clock: nil)
        }
        #expect(throws: Problem.self) {
            _ = try GanttDateBounds.timeBlock(for: task, items: [task, task], catalog: nil)
        }
    }

    @Test("次日顺延保留原时刻，容量、周计划、快捷操作和最终提交均检查任务及上级截止")
    func retainedClock() throws {
        try isolated { store, start in
            let monday = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let sunday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: monday))
            let morning = try #require(Sample.morning.exactDate(on: monday))
            let parent = PlanItem(title: "课程", due: morning)
            let child = PlanItem(title: "第一章", planned: sunday, due: monday, localParentID: parent.id,
                                 plannedClock: Sample.afternoon)
            let tight = PlanItem(title: "测验", planned: sunday, due: morning, plannedClock: Sample.afternoon)
            let valid = PlanItem(title: "笔记", planned: sunday, due: monday, plannedClock: Sample.afternoon)
            for task in [parent, child, tight, valid] { try store.save(task, replacing: nil) }
            let baseline = store.items
            let version = store.generation
            let changes = [child.id: monday, tight.id: monday, valid.id: monday]
            let capacity = try MoveCapacity(items: baseline, changes: changes)
            #expect(capacity.conflictCount == 2)
            let board = try WeekSchedule(items: baseline, start: start)
            let page = try board.preview(.init(changes: changes))
            #expect(page.conflicts == Set([child.id, tight.id]))
            #expect(throws: Problem.self) {
                try store.reschedule(start: start, changes: changes, reason: Sample.reason, version: version)
            }
            let allowed = try #require(baseline.first { $0.id == valid.id })
            var moved = allowed
            moved.planned = monday
            for id in page.conflicts {
                let source = try #require(baseline.first { $0.id == id })
                var shifted = source
                shifted.planned = monday
                #expect(throws: Problem.self) {
                    _ = try store.quickMove(source, to: monday, reason: Sample.reason, version: version)
                }
                #expect(throws: Problem.self) {
                    try store.commitBatch([(allowed, moved, Sample.reason), (source, shifted, Sample.reason)],
                                          version: version)
                }
                #expect(store.items == baseline && store.generation == version)
            }
            try store.commitBatch([(allowed, moved, Sample.reason)], version: version)
            let updated = try #require(store.items.first { $0.id == valid.id })
            #expect(updated.planned == monday && updated.plannedClock == Sample.afternoon)
            let remaining = try #require(store.items.first { $0.id == tight.id })
            _ = try store.quickMove(remaining, to: nil, reason: Sample.reason, version: store.generation)
            let cleared = try #require(store.items.first { $0.id == tight.id })
            #expect(cleared.planned == nil && cleared.plannedClock == nil)
        }
    }

    @Test("批量提交按父项调整后的截止校验，与父子顺序无关")
    func stagedParentLimit() throws {
        try isolated { store, day in
            let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: day))
            let parent = PlanItem(title: "阅读", due: next)
            let child = PlanItem(title: "精读", planned: day, localParentID: parent.id, plannedClock: Sample.afternoon)
            try store.save(parent, replacing: nil)
            try store.save(child, replacing: nil)
            let saved = try #require(store.items.first { $0.id == child.id })
            var shifted = saved, earlier = parent
            shifted.planned = next
            let morning = try #require(Sample.morning.exactDate(on: next))
            earlier.due = morning
            let version = store.generation
            let updates: [(before: PlanItem, after: PlanItem, reason: String)] = [
                (saved, shifted, Sample.reason), (parent, earlier, Sample.reason)
            ]
            for changes in [updates, Array(updates.reversed())] {
                #expect(throws: Problem.self) { try store.commitBatch(changes, version: version) }
                #expect(store.generation == version)
            }
        }
    }

    @Test("没有截止日也拒绝夏令时跳过或重复的时刻")
    func invalidCivilTime() throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let task = PlanItem(title: Sample.title)
        let bounds = GanttDateBounds()
        for (month, day, hour) in [(3, 8, 2), (11, 1, 1)] {
            let date = try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day)))
            let clock = PlanClock(hour: hour, minute: Sample.clock.minute)
            #expect(throws: Problem.self) {
                try bounds.validateTimeBlock(for: task, day: date, clock: clock, zone: calendar.timeZone)
            }
            try bounds.validateTimeBlock(for: task, day: date, clock: Sample.clock, zone: calendar.timeZone)
        }
    }
}
