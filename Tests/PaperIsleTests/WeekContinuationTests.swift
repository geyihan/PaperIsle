import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("复盘接续下周与分段预览")
struct WeekContinuationTests {
    private enum F {
        static let monday = "2026-12-28"
        static let reading = "阅读与整理", work = "校对文档", hidden = "其他项目"
        static let hour = PlanClock.minutesPerHour, unit = PlanWorkPolicy.secondsPerMinute
        static let half = PlanCapacitySettings.defaultBlock, one = 1, two = 2, three = 3
        static let morning = PlanCapacitySettings().workdayStart
        static let estimate = hour * three
        static let bad = ["", "0", "-3", "00.3", "２０", "10 ", "999999999999999999999999"]
    }
    private let monday: Date, next: Date, close: Date
    private let version = UUID()

    init() throws {
        let start = try WeekPolicy.decode(F.monday)
        let target = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        monday = start
        next = target
        close = try #require(WeekPolicy.shift(target, by: WeekPolicy.next))
    }

    private func study() throws -> PlanItem {
        var item = PlanItem(title: F.reading, estimatedMinutes: F.estimate)
        try item.setScheduleParts([.init(day: monday, clock: F.morning, minutes: F.hour),
                                   .init(day: next, clock: F.morning, minutes: F.hour, schedulePinned: true)])
        let stamp = try #require(F.morning.exactDate(on: monday))
        let end = stamp.addingTimeInterval(TimeInterval(F.hour * F.unit))
        try item.recordWork(.init(kind: .manual, spans: [.init(start: stamp, end: end)]))
        return item
    }

    private func source(_ items: [PlanItem], now: Date? = nil,
                        history: WeekBaselineArchive.History = .init()) throws -> SmartBatchInput {
        let date = now ?? next
        var filter = PlanFilter(scope: .week, focus: monday)
        filter.source = .local
        let report = try WeekReflection(items: items, preferences: .init(), filter: filter, now: date, history: history)
        return try WeekContinuation.input(analysis: report.analysis, focus: monday, items: items,
                                          version: version, omniEnabled: false, now: date)
    }

    @Test("沿用复盘来源范围，保留已有分段，只在下一自然周补差额，同批其他任务同样先扣实际投入")
    func scopedReview() throws {
        let course = try study()
        let job = PlanItem(title: F.work, planned: monday, estimatedMinutes: F.hour, actualMinutes: F.half)
        let note = PlanItem(title: F.hidden, origin: .markdown, planned: monday,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: PlanArchivePolicy.firstPosition, text: F.hidden, heading: nil))
        let done = PlanItem(title: F.work, status: .done, planned: monday, completed: monday)
        let cancelled = PlanItem(title: F.work, status: .cancelled, planned: monday)
        let all = [course, job, note, done, cancelled]
        let input = try source(all)
        #expect(input.source == .nextWeek && input.day == next && input.items.count == F.two)
        let draft = SmartBatchPanelDraft(input: input)
        let request = try draft.request(for: input)
        #expect(request.selected == [course.id, job.id])
        #expect(request.minutes == [job.id: F.half])
        #expect(request.remaining == [course.id: F.hour * F.two])
        #expect(request.endExclusive == close)
        #expect(try request.range(now: next) == DateInterval(start: next, end: close))
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let preview = try SmartBatchPlan(request: request, now: next, feed: .init(status: .off),
            enabled: false, readable: false, items: all, catalog: nil, preferences: .init(),
            dependencies: [], archive: .init(home: home))
        let row = try #require(preview.rows.first { $0.id == course.id })
        #expect(row.minutes == F.hour && preview.count == F.two)
        #expect(preview.rows.flatMap(\.slots).allSatisfy { $0.start >= next && $0.end <= close })
        #expect(preview.days.count == PlanPolicy.weekDays)
        #expect(throws: Problem.self) { try source(all, now: close) }
    }

    @Test("已经移到下周、已固定、已排满及手动暂缓不会被自动改期")
    func covered() throws {
        let original = PlanItem(title: F.work, planned: monday, estimatedMinutes: F.hour)
        let deferred = PlanItem(title: F.hidden, planned: monday)
        let base = try WeekBaseline.capture(items: [original, deferred], preferences: .init(), catalog: nil,
            period: ReportPeriod(unit: .week, focus: monday, now: monday))
        var moved = original, paused = deferred
        moved.planned = next
        paused.planned = nil
        var full = try study()
        full.estimatedMinutes = F.hour * F.two
        let fixed = PlanItem(title: F.work, planned: monday, estimatedMinutes: F.hour, schedulePinned: true)
        let input = try source([moved, full, paused, fixed], history: .init(weeks: [base]))
        #expect(Set(input.items.map(\.id)) == [moved.id, full.id, fixed.id])
        #expect(SmartBatchPanelDraft(input: input).selected.isEmpty)
        #expect(input.exclusion(moved) == SmartBatchInput.Note.existing)
        #expect(input.exclusion(full) == SmartBatchInput.Note.preserved)
        #expect(input.exclusion(fixed) == SmartBatchInput.Note.fixed)
        for invalid in input.items {
            let draft = SmartBatchPanelDraft(items: [invalid])
            #expect(throws: Problem.self) { try draft.request(for: input) }
        }
    }

    @Test("子任务未排期也不把有独立复盘分钟的父任务加入下周候选")
    func parentWithUnscheduledChild() throws {
        let parent = PlanItem(title: F.work, planned: monday, estimatedMinutes: F.hour)
        let child = PlanItem(title: F.hidden, localParentID: parent.id)
        let other = PlanItem(title: F.reading, planned: monday, estimatedMinutes: F.half)
        let input = try source([parent, child, other])
        #expect(input.items == [other])
        #expect(throws: Problem.self) { try source([parent, child]) }
    }

    @Test("手动确认剩余量，未估时不猜测，非法及重复选择不能提交")
    func manual() throws {
        var task = try study()
        task.estimatedMinutes = nil
        let input = try source([task])
        var draft = SmartBatchPanelDraft(input: input)
        #expect(draft.selected.isEmpty)
        draft.select(task.id, checked: true)
        #expect(throws: Problem.self) { try draft.request(for: input) }
        for value in F.bad {
            draft.durations[task.id] = value
            #expect(throws: Problem.self) { try draft.request(for: input) }
        }
        draft.durations[task.id] = String(F.hour + F.half)
        let request = try draft.request(for: input)
        #expect(request.minutes.isEmpty && request.remaining[task.id] == F.hour + F.half)
        let reused = SmartBatchInput(source: .remainder, day: next, version: version, omniEnabled: false,
                                     items: [task, task], now: next)
        #expect(throws: Problem.self) { try draft.request(for: reused) }
    }

    @Test("补排面板停留到原有分段开始或结束，重新计算前必须重开")
    func staleMinutes() throws {
        let task = try study()
        let input = try source([task])
        let request = try SmartBatchPanelDraft(input: input).request(for: input)
        let start = try #require(F.morning.exactDate(on: next))
        try input.checkTime(for: request, at: next)
        #expect(throws: Problem.self) { try input.checkTime(for: request, at: start) }
        #expect(throws: Problem.self) {
            try input.checkTime(for: request, at: start.addingTimeInterval(TimeInterval(F.hour * F.unit)))
        }
    }

    @Test("外部任务有投入时不预选，手动选中保持原始整项时长")
    func externalTime() throws {
        let external = PlanItem(title: F.work, origin: .omniFocus, planned: monday, remoteID: "practice",
                                estimatedMinutes: F.hour, actualMinutes: F.hour)
        let input = SmartBatchInput(source: .nextWeek, day: next, version: version, omniEnabled: true,
                                    items: [external], now: next)
        var draft = SmartBatchPanelDraft(input: input)
        #expect(draft.selected.isEmpty)
        draft.select(external.id, checked: true)
        let request = try draft.request(for: input)
        #expect(request.minutes.isEmpty && request.remaining.isEmpty && request.selected == [external.id])
    }

    @MainActor @Test("确认周计划不改变任务版本，落盘前仍须检查复盘来源")
    func changedBasis() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let day = monday
        let store = PlanStore(home: home, weekClock: { day }, weekCatalog: { false })
        let saved = PlanItem(title: F.reading, planned: day, estimatedMinutes: F.hour)
        try store.save(saved, replacing: nil)
        let record = try #require(store.items.first)
        let request = SmartBatchRequest(day: next, version: store.generation, selected: [record.id], endExclusive: close)
        let preview = try SmartBatchPlan(request: request, now: day, feed: .init(status: .off), enabled: false,
            readable: false, items: store.items, catalog: nil, preferences: store.preferences,
            dependencies: [], archive: .init(home: home))
        #expect(preview.count == F.one)
        let archive = WeekBaselineArchive(home: home)
        let observed = try archive.read()
        let confirmation = try store.previewWeekConfirmation(focus: day, omniEnabled: false)
        try store.confirmWeek(confirmation, omniEnabled: false)
        #expect(store.generation == request.version)
        #expect(throws: Problem.self) {
            _ = try store.commitSmartBatch(preview, refreshed: preview, calendarRevision: UUID(), now: day) {
                try archive.check(observed)
            }
        }
        #expect(store.generation == request.version && store.items == [record] && store.smartBatchUndo == nil)
    }

    @Test("精确补排保留周末落点，普通批次不得借用补排权限")
    func placement() throws {
        let course = try study()
        let sunday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: close))
        let drop = try #require(F.morning.exactDate(on: sunday))
        let input = SmartBatchInput(source: .remainder, day: next, version: version, omniEnabled: false,
                                   items: [course], placement: drop, now: next)
        let draft = SmartBatchPanelDraft(input: input)
        #expect(draft.weekends)
        #expect(try draft.request(for: input).placement == drop)
        let other = SmartBatchInput(source: .backlog, day: next, version: version, omniEnabled: false,
                                   items: [course], placement: drop, now: next)
        #expect(throws: Problem.self) { try draft.request(for: other) }
    }
}
