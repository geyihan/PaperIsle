import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("确认周计划和首份估时")
struct WeekPlanConfirmationTests {
    private enum F {
        static let monday = "2026-12-28"
        static let study = "阅读练习", work = "发布核对", other = "整理笔记", remote = "待核对项目"
        static let externalID = "reviewable", reason = "重新安排练习"
        static let notes = WeekNotes(summary: "手动保存的周总结")
        static let half = 30, hour = 60, revised = 90
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let afternoon = PlanClock(hour: 14, minute: .zero)
        static let dayBefore = 1, firstHour = 10, secondHour = 11
        static let one = 1, two = 2
        static let unit = PlanWorkPolicy.secondsPerMinute
        static let corrupt = Data("{".utf8)
    }

    @MainActor
    private final class Clock {
        var now: Date
        var allowed = true
        init(_ now: Date) { self.now = now }

        func store(_ home: URL) -> PlanStore {
            PlanStore(home: home, weekClock: { self.now }, weekCatalog: { self.allowed })
        }
    }

    private func isolated(_ run: (URL, Date, Date, Clock) throws -> Void) throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let start = try WeekPolicy.decode(F.monday)
        let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
        try run(home, start, next, Clock(start))
    }

    @Test("先保存一项再补排整周，以确认版核对计划、以首版核对估时，不改实际、手写快照和原计划文件")
    func assembledWeek() throws {
        try isolated { home, start, next, clock in
            let store = clock.store(home)
            let archive = WeekBaselineArchive(home: home)
            try store.save(PlanItem(title: F.study, planned: start, estimatedMinutes: F.hour), replacing: nil)
            let automatic = try archive.read()
            #expect(automatic.history.schema == WeekBaselinePolicy.automaticSchema)
            let saved = try #require(store.items.first)
            var updated = saved
            updated.estimatedMinutes = F.revised
            try store.save(updated, replacing: saved)
            var work = PlanItem(title: F.work, estimatedMinutes: F.revised)
            try work.setScheduleParts([.init(day: start, clock: F.morning, minutes: F.half),
                                       .init(day: start, clock: F.afternoon, minutes: F.half),
                                       .init(day: next, clock: F.morning, minutes: F.half)])
            try store.save(work, replacing: nil)
            try store.save(PlanItem(title: F.other, planned: start, extra: true), replacing: nil)
            try store.saveWeek(start: start, notes: F.notes, version: store.generation)
            let file = home.appending(path: PlanArchivePolicy.file)
            let plan = try Data(contentsOf: file)
            let version = store.generation
            let proposal = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            #expect(proposal.count == F.two && proposal.minutes == F.revised + F.hour)
            #expect(proposal.missing == .zero && proposal.confirmedAt == nil && proposal.firstCapturedAt == start)
            try archive.check(automatic)
            clock.now = start.addingTimeInterval(TimeInterval(F.unit))
            let time = try store.confirmWeek(proposal, omniEnabled: false)
            #expect(time == clock.now)
            #expect(store.generation == version && store.weeks.first?.notes == F.notes)
            #expect(try Data(contentsOf: file) == plan)
            #expect(throws: Problem.self) { try archive.check(automatic) }
            let history = try archive.read().history
            let confirmed = try #require(history.baseline(for: start))
            #expect(history.schema == WeekBaselinePolicy.schema && confirmed.isConfirmed)
            #expect(confirmed.capturedAt == time && confirmed.firstCapturedAt == start)
            #expect(confirmed.confirmation?.automatic?.entries == automatic.weeks.first?.entries)
            let reopened = try clock.store(home).previewWeekConfirmation(focus: start, omniEnabled: false)
            #expect(reopened.confirmedAt == time && reopened.minutes == proposal.minutes)
            var done = updated
            let begin = next.addingTimeInterval(-TimeInterval(F.half * F.unit))
            let end = next.addingTimeInterval(TimeInterval(F.half * F.unit))
            try done.recordWork(.init(kind: .manual, spans: [.init(start: begin, end: end)]))
            done.status = .done
            done.completed = end
            func review(_ focus: Date) throws -> WeekVariance {
                try WeekReflection(items: [work, done], preferences: .init(), filter: .init(focus: focus),
                                   now: end, history: history).analysis
            }
            let first = try review(start), second = try review(next)
            #expect(first.planned == F.two && first.minutes == proposal.minutes && first.added == .zero)
            #expect(first.seconds == F.half * F.unit && second.seconds == F.half * F.unit)
            #expect(first.estimates.isEmpty && second.estimates.count == F.one)
            #expect(second.estimates.first?.estimate == F.hour && second.estimates.first?.delta == .zero)
        }
    }

    @Test("首次缺估时即使确认前补填也保留缺值，确认后增加的任务不进入分母")
    func noRetroactiveEstimate() throws {
        try isolated { home, start, _, clock in
            let store = clock.store(home)
            try store.save(PlanItem(title: F.study, planned: start), replacing: nil)
            let saved = try #require(store.items.first)
            var revised = saved
            revised.estimatedMinutes = F.revised
            try store.save(revised, replacing: saved)
            try store.save(PlanItem(title: F.work, planned: start), replacing: nil)
            let draft = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            #expect(draft.missing == F.one && draft.minutes == F.revised)
            try store.confirmWeek(draft, omniEnabled: false)
            try store.save(PlanItem(title: F.other, planned: start), replacing: nil)
            let history = try WeekBaselineArchive(home: home).read().history
            let first = try #require(history.firstEntries(through: start)[WeekBaseline.Identity(saved)])
            #expect(first.estimate == nil)
            let result = try WeekReflection(items: store.items, preferences: .init(), filter: .init(focus: start),
                                            now: start, history: history).analysis
            #expect(result.planned == F.two && result.added == F.one)
        }
    }

    @Test("先确认下周再安排本周，按实际留存顺序取估时，不阻止本周留存或覆盖已确认下周")
    func earlyConfirmation() throws {
        try isolated { home, start, next, clock in
            let store = clock.store(home)
            let calendar = PlanPolicy.calendar
            let sunday = try #require(calendar.date(byAdding: .day, value: -F.dayBefore, to: next))
            clock.now = try #require(calendar.date(byAdding: .hour, value: F.firstHour, to: sunday))
            try store.save(PlanItem(title: F.study, planned: next, estimatedMinutes: F.hour), replacing: nil)
            let proposal = try store.previewWeekConfirmation(focus: next, omniEnabled: false)
            #expect(proposal.start == next && proposal.firstCapturedAt == nil)
            let early = try store.confirmWeek(proposal, omniEnabled: false)
            let saved = try #require(store.items.first)
            clock.now = try #require(calendar.date(byAdding: .hour, value: F.secondHour, to: sunday))
            var revised = saved
            revised.estimatedMinutes = F.revised
            revised.planned = sunday
            try store.save(revised, replacing: saved, reason: F.reason)
            let current = try store.previewWeekConfirmation(focus: sunday, omniEnabled: false)
            #expect(current.firstCapturedAt == clock.now)
            try store.confirmWeek(current, omniEnabled: false)
            let archive = WeekBaselineArchive(home: home)
            let history = try archive.read().history
            #expect(history.weeks.map(\.week) == [WeekPolicy.key(start), WeekPolicy.key(next)])
            #expect(history.weeks.first?.entries.first?.minutes == F.revised)
            #expect(history.weeks.last?.confirmedInAdvance == true && history.weeks.last?.capturedAt == early)
            let first = history.prior(to: next).firstEntries(through: next)
            #expect(first[WeekBaseline.Identity(saved)]?.estimate == F.hour)
            var done = try #require(store.items.first)
            done.status = .done
            done.completed = clock.now
            let report = try WeekReflection(items: [done], preferences: .init(), filter: .init(focus: start),
                                            now: next, history: history).analysis
            #expect(report.minutes == F.revised && report.estimates.first?.estimate == F.hour)
            clock.now = next
            try store.save(PlanItem(title: F.other, planned: next), replacing: nil)
            #expect(try archive.read().history == history)
        }
    }

    @Test("周一零点确认本周不会被上一周的整项估时采纳")
    func midnight() throws {
        try isolated { home, start, next, clock in
            let store = clock.store(home)
            try store.save(PlanItem(title: F.study, planned: next, estimatedMinutes: F.hour), replacing: nil)
            clock.now = next
            let current = try store.previewWeekConfirmation(focus: next, omniEnabled: false)
            try store.confirmWeek(current, omniEnabled: false)
            let history = try WeekBaselineArchive(home: home).read().history
            #expect(history.prior(to: next).weeks.isEmpty)
            var done = try #require(store.items.first)
            done.estimatedMinutes = F.revised
            done.status = .done
            done.completed = next.addingTimeInterval(-TimeInterval(F.unit))
            let report = try WeekReflection(items: [done], preferences: .init(), filter: .init(focus: start),
                                            now: next, history: history).analysis
            #expect(report.estimates.first?.estimatedAtCapture == false && report.estimates.first?.estimate == F.revised)
        }
    }

    @Test("提前确认不挤占过往十二周，非法捕获日期、旧格式伪造确认和损坏空周均拒绝")
    func retentionAndValidation() throws {
        try isolated { home, start, next, clock in
            let archive = WeekBaselineArchive(home: home)
            let count = WeekBaselinePolicy.maxWeeks
            for index in (.zero..<count).reversed() {
                let day = try #require(WeekPolicy.shift(start, by: -index))
                let period = try ReportPeriod(unit: .week, focus: day, now: day)
                let item = PlanItem(title: F.study, planned: day, estimatedMinutes: F.hour)
                let saved = try archive.record(period: period, verify: {}) {
                    try WeekBaseline.capture(items: [item], preferences: .init(), catalog: nil, period: period)
                }
                #expect(saved)
            }
            let previous = try archive.read()
            let store = clock.store(home)
            try store.save(PlanItem(title: F.work, planned: next), replacing: nil)
            let candidate = try store.previewWeekConfirmation(focus: next, omniEnabled: false)
            try store.confirmWeek(candidate, omniEnabled: false)
            let history = try archive.read().history
            #expect(history.weeks.count == WeekBaselinePolicy.includingUpcoming)
            #expect(Array(history.weeks.dropLast()) == previous.weeks)
            var invalid = history
            invalid.schema = WeekBaselinePolicy.automaticSchema
            #expect(throws: Problem.self) { try invalid.validate() }
            let confirmed = try #require(history.weeks.last)
            let late = WeekBaseline(week: confirmed.week, capturedAt: confirmed.capturedAt, zone: confirmed.zone,
                                    entries: confirmed.entries, confirmation: .init(preparedAt: next))
            #expect(throws: Problem.self) { try late.validate() }
            var empty = confirmed
            empty.entries.removeAll()
            #expect(throws: Problem.self) { try empty.validate() }
            let following = try #require(WeekPolicy.shift(next, by: WeekPolicy.next))
            clock.now = following
            try store.save(PlanItem(title: F.other, planned: following), replacing: nil)
            let rolled = try archive.read().history
            #expect(rolled.weeks.count == count && rolled.baseline(for: next) == confirmed)
        }
    }

    @Test("确认仅限本周和下周，排除空周、纯计划外、非法日期、时钟回退、许可变化和跨周草稿")
    func boundaries() throws {
        try isolated { home, start, next, clock in
            let store = clock.store(home)
            let prior = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
            let later = try #require(WeekPolicy.shift(next, by: WeekPolicy.next))
            try store.save(PlanItem(title: F.study, planned: start, extra: true), replacing: nil)
            for date in [start, prior, later, next, Date(timeIntervalSinceReferenceDate: .nan)] {
                #expect(throws: Problem.self) { try store.previewWeekConfirmation(focus: date, omniEnabled: false) }
            }
            try store.save(PlanItem(title: F.work, planned: next), replacing: nil)
            let active = try store.previewWeekConfirmation(focus: next, omniEnabled: true)
            #expect(throws: Problem.self) { try store.confirmWeek(active, omniEnabled: false) }
            clock.allowed = false
            #expect(throws: Problem.self) { try store.confirmWeek(active, omniEnabled: true) }
            let preview = try store.previewWeekConfirmation(focus: next, omniEnabled: false)
            clock.now = prior
            #expect(throws: Problem.self) { try store.confirmWeek(preview, omniEnabled: false) }
            clock.now = next
            #expect(throws: Problem.self) { try store.confirmWeek(preview, omniEnabled: false) }
            #expect(try WeekBaselineArchive(home: home).read().isEmpty)
        }
    }

    @Test("同一草稿和其他窗口均不能重放，写入必须持有资料目录锁")
    func replay() throws {
        try isolated { home, start, _, clock in
            let store = clock.store(home)
            try store.save(PlanItem(title: F.study, planned: start), replacing: nil)
            let other = clock.store(home)
            let a = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            let b = try other.previewWeekConfirmation(focus: start, omniEnabled: false)
            let file = try LocalArchiveFile<PlanArchivePolicy>(home: home)
            _ = try file.exclusively {
                #expect(throws: Problem.self) { try store.confirmWeek(a, omniEnabled: false) }
            }
            try store.confirmWeek(a, omniEnabled: false)
            let archive = WeekBaselineArchive(home: home)
            let snapshot = try archive.read()
            #expect(throws: Problem.self) { try store.confirmWeek(a, omniEnabled: false) }
            #expect(throws: Problem.self) { try other.confirmWeek(b, omniEnabled: false) }
            let again = try other.previewWeekConfirmation(focus: start, omniEnabled: false)
            #expect(again.confirmedAt == start)
            #expect(throws: Problem.self) { try other.confirmWeek(again, omniEnabled: false) }
            try archive.check(snapshot)
        }
    }

    @Test("另一个窗口改计划或归档损坏时保留原文件")
    func changedPlanAndDamagedHistory() throws {
        try isolated { home, start, _, clock in
            let store = clock.store(home)
            try store.save(PlanItem(title: F.study, planned: start), replacing: nil)
            let a = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            let other = clock.store(home)
            try other.save(PlanItem(title: F.work, planned: start), replacing: nil)
            #expect(throws: Problem.self) { try store.confirmWeek(a, omniEnabled: false) }
            let b = try other.previewWeekConfirmation(focus: start, omniEnabled: false)
            let file = home.appending(path: WeekBaselinePolicy.file)
            try F.corrupt.write(to: file)
            #expect(throws: Problem.self) { try other.confirmWeek(b, omniEnabled: false) }
            #expect(throws: Problem.self) { try other.previewWeekConfirmation(focus: start, omniEnabled: false) }
            #expect(try Data(contentsOf: file) == F.corrupt)
        }
    }

    @Test("资料目录被替换，即使有同样计划字节也不允许按旧预览确认")
    func swappedDirectory() throws {
        try isolated { home, start, _, clock in
            let store = clock.store(home)
            try store.save(PlanItem(title: F.study, planned: start), replacing: nil)
            let preview = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            let other = home.deletingLastPathComponent().appending(path: UUID().uuidString)
            let files = FileManager.default
            try files.moveItem(at: home, to: other)
            defer { try? files.removeItem(at: other) }
            try files.copyItem(at: other, to: home)
            let archive = WeekBaselineArchive(home: home)
            let snapshot = try archive.read()
            #expect(throws: Problem.self) { try store.confirmWeek(preview, omniEnabled: false) }
            try archive.check(snapshot)
        }
    }

    @Test("清理外部副本会同时清理自动版和确认版，保留首份本机估时")
    func clearRemote() throws {
        try isolated { home, start, _, clock in
            let seed = PlanStore(home: home)
            try seed.save(PlanItem(title: F.study, planned: start, estimatedMinutes: F.hour), replacing: nil)
            let remote = OmniPlanRecord(id: F.externalID, title: F.remote, project: nil, tags: [],
                                        planned: start, due: nil, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [remote.id], parents: [:],
                                      tags: [], plannedDates: [remote.id: start], displayOnly: [])
            try seed.mergeSnapshot(OmniSnapshot(items: [remote], catalog: catalog), links: [], at: start)
            let store = clock.store(home)
            let local = try #require(store.items.first { $0.origin == .local })
            var moved = local
            moved.planned = nil
            try store.save(moved, replacing: local, reason: F.reason)
            let proposal = try store.previewWeekConfirmation(focus: start, omniEnabled: true)
            #expect(proposal.count == F.one)
            try store.confirmWeek(proposal, omniEnabled: true)
            #expect(try store.clearRemote())
            let history = try WeekBaselineArchive(home: home).read().history
            let week = try #require(history.baseline(for: start))
            #expect(week.isConfirmed && week.entries.isEmpty)
            #expect(week.confirmation?.automatic?.entries.map(\.id) == [local.reviewIdentity])
            #expect(history.firstEntries(through: start)[WeekBaseline.Identity(local)]?.estimate == F.hour)
            let result = try store.previewWeekConfirmation(focus: start, omniEnabled: false)
            #expect(result.count == .zero && result.confirmedAt == start)
        }
    }
}
