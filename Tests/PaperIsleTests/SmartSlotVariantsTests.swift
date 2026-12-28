import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("智能排期方案、偏好及原时段确认")
struct SmartSlotVariantsTests {
    private enum Sample {
        static let start = "2026-12-28"
        static let title = "公开课练习"
        static let project = "课程练习"
        static let otherProject = "整理资料"
        static let morning = 9, noon = 12, afternoon = 14, evening = 18, night = 21
        static let hour = PlanClock.minutesPerHour, half = PlanCapacitySettings.defaultBlock
        static let minimum = 45, sessions = 3
        static let short = 10
        static let following = WeekPolicy.next
        static let study = SmartSlotOptions(mode: .split, period: .evening, minimumMinutes: half)
        static let schedule = PlanCapacitySettings(workdayStart: .init(hour: morning, minute: .zero),
                                                  workdayEnd: .init(hour: night, minute: .zero))
    }

    private let monday: Date
    private let version = UUID()
    private let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    init() throws {
        monday = try WeekPolicy.decode(Sample.start)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    private func at(_ hour: Int, offset: Int = .zero) throws -> Date {
        let day = try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: monday))
        return try #require(PlanClock(hour: hour, minute: .zero).exactDate(on: day))
    }

    private func make(_ request: SmartSlotRequest, options: SmartSlotOptions = .init(),
                      busy: [CalendarBusySpan] = [], settings: PlanCapacitySettings = Sample.schedule,
                      others: [PlanItem] = [], exact: Bool = false) throws -> SmartSlotPlan {
        try SmartSlotPlan(request: request, now: monday, feed: .init(status: .ready, spans: busy),
                          enabled: true, readable: true, items: [request.item] + others, catalog: nil,
                          preferences: .init(capacitySettings: settings), dependencies: [],
                          archive: .init(home: home), options: options, exactReservation: exact)
    }

    @Test("新增早间空档后仍可确认原选择，拒绝新重叠和偏好变化")
    func rankingIsNotValidity() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let item = PlanItem(title: Sample.title, estimatedMinutes: Sample.hour)
        let request = SmartSlotRequest(item: item, day: monday, version: version)
        let event = CalendarBusySpan(start: try at(Sample.morning), end: try at(Sample.noon), isAllDay: false)
        let shown = try make(request, busy: [event])
        let chosen = try #require(shown.slots.first)
        #expect(chosen.start == event.end)
        let fresh = try make(request)
        #expect(!fresh.slots.contains(chosen))
        let accepted = try shown.proposal(for: chosen, refreshed: fresh, now: monday)
        #expect(accepted.targetClock == PlanClock(date: chosen.start))
        let occupied = CalendarBusySpan(start: chosen.start, end: chosen.end, isAllDay: false)
        let conflict = try make(request, busy: [occupied])
        #expect(throws: Problem.self) { try shown.proposal(for: chosen, refreshed: conflict, now: monday) }
        let changed = try make(request, options: .init(mode: .continuous))
        #expect(throws: Problem.self) { try shown.proposal(for: chosen, refreshed: changed, now: monday) }
    }

    @Test("有连续选择时仍能按晚间分段，重排后保留估时和唯一实际日志")
    func balancedEvenings() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var task = PlanItem(title: Sample.title, estimatedMinutes: Sample.hour * Sample.sessions)
        let start = try at(Sample.morning)
        let work = DateInterval(start: start, duration: TimeInterval(Sample.half) * GanttSlotPlan.secondsPerMinute)
        try task.recordWork(.init(kind: .manual, spans: [.init(start: work.start, end: work.end)]))
        let request = SmartSlotRequest(item: task, day: monday, version: version)
        let continuous = try make(request, options: .init(mode: .continuous, period: .evening))
        #expect(continuous.balanced == nil && continuous.split == nil)
        let evening = try at(Sample.evening)
        #expect(continuous.slots.first?.start == evening)
        #expect(continuous.slots.contains { $0.start == start })
        let plan = try make(request, options: Sample.study)
        #expect(plan.slots.isEmpty)
        let balanced = try #require(plan.balanced)
        let expected = try (.zero..<Sample.sessions).map { try at(Sample.evening, offset: $0) }
        #expect(balanced.slots.map(\.start) == expected)
        let refreshed = try make(request, options: Sample.study)
        let result = try plan.splitProposal(for: balanced, refreshed: refreshed, now: monday)
        #expect(result.id == task.id && result.estimatedMinutes == task.estimatedMinutes)
        #expect(result.scheduleParts?.map(\.minutes) == Array(repeating: Sample.hour, count: Sample.sessions))
        #expect(result.actualMinutes == Sample.half && result.workLog == task.workLog)
        // A cancellation offers an earlier first day. Keep the three days
        // that were actually shown when they are all still feasible.
        let firstBusy = CalendarBusySpan(start: evening, end: try at(Sample.night), isAllDay: false)
        let before = try make(request, options: Sample.study, busy: [firstBusy])
        let previous = try #require(before.balanced)
        #expect(previous != balanced)
        let kept = try before.splitProposal(for: previous, refreshed: refreshed, now: monday)
        let parts = try #require(kept.scheduleParts)
        let intervals = try parts.map { try $0.interval() }
        #expect(intervals == previous.slots)
        let second = try #require(balanced.slots.dropFirst().first)
        let changed = try make(request, options: Sample.study,
                               busy: [.init(start: second.start, end: second.end, isAllDay: false)])
        #expect(throws: Problem.self) { try plan.splitProposal(for: balanced, refreshed: changed, now: monday) }
        let forged = SmartSlotPlan.Split(slots: Array(balanced.slots.dropLast()), remainingMinutes: .zero)
        #expect(throws: Problem.self) { try plan.splitProposal(for: forged, refreshed: refreshed, now: monday) }
    }

    @Test("两段共享当日容量，最短时长保留至最后一段，确认时核对总量")
    func sharedDailyBudget() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let total = Sample.hour + Sample.half
        let task = PlanItem(title: Sample.title, due: monday, estimatedMinutes: total)
        let request = SmartSlotRequest(item: task, day: monday, version: version)
        let windows = [Sample.morning, Sample.afternoon].map { hour in
            PlanAvailabilityWindow(start: .init(hour: hour, minute: .zero),
                                   end: .init(hour: hour + Sample.following, minute: .zero))
        }
        let settings = PlanCapacitySettings(dailyWorkMinutes: total,
                                            availabilityWindows: [PlanPolicy.monday: windows])
        let options = SmartSlotOptions(mode: .split, minimumMinutes: Sample.minimum)
        let plan = try make(request, options: options, settings: settings)
        let selected = try #require(plan.balanced)
        let result = try plan.splitProposal(for: selected, refreshed: plan, now: monday)
        #expect(result.scheduleParts?.map(\.minutes) == [Sample.minimum, Sample.minimum])
        let other = PlanItem(title: Sample.otherProject, planned: monday, estimatedMinutes: Sample.half)
        let full = try make(request, options: options, settings: settings, others: [other])
        #expect(full.explanation != nil && full.balanced == nil)
        #expect(throws: Problem.self) { try plan.splitProposal(for: selected, refreshed: full, now: monday) }
        let invalid = try make(request, options: .init(mode: .split, minimumMinutes: Sample.hour), settings: settings)
        #expect(invalid.balanced == nil && invalid.split == nil && invalid.explanation != nil)
    }

    @Test("限制目标日期、拒绝固定项和非法最短时间")
    func boundedSearch() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var item = PlanItem(title: Sample.title, planned: monday, estimatedMinutes: Sample.hour)
        let tomorrow = try at(.zero, offset: Sample.following)
        let request = SmartSlotRequest(item: item, day: monday, version: version, endExclusive: tomorrow)
        let plan = try make(request)
        #expect(plan.range.end == tomorrow && plan.slots.allSatisfy { $0.end <= tomorrow })
        for end in [monday, try at(Sample.evening), Date.distantFuture] {
            var invalid = request
            invalid.endExclusive = end
            #expect(throws: Problem.self) { try invalid.range(now: monday) }
        }
        for value in [Int.min, .zero, Int.max] {
            #expect(throws: Problem.self) { try make(request, options: .init(minimumMinutes: value)) }
        }
        item.schedulePinned = true
        let fixed = SmartSlotRequest(item: item, day: monday, version: version)
        #expect(throws: Problem.self) { try make(fixed) }
    }

    @Test("短预约可放入不足网格最小时长的空档，普通整项写入不可冒用")
    func exactReservation() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let start = try at(Sample.morning)
        let short = DateInterval(start: start, duration: TimeInterval(Sample.short) * GanttSlotPlan.secondsPerMinute)
        let item = PlanItem(title: Sample.title, due: short.end, estimatedMinutes: Sample.hour)
        let request = SmartSlotRequest(item: item, day: monday, version: version, minutes: Sample.short)
        let ordinary = try make(request)
        #expect(ordinary.slots.isEmpty)
        let batch = try make(request, exact: true)
        #expect(batch.slots == [short])
        #expect(throws: Problem.self) { try batch.proposal(for: short, refreshed: batch, now: monday) }
        var invalid = request
        invalid.minutes = Sample.hour + Sample.short
        #expect(throws: Problem.self) { try make(invalid, exact: true) }
        invalid.minutes = nil
        #expect(throws: Problem.self) { try make(invalid, exact: true) }
    }

    @Test("偏好默认不保存，区分工作范围和项目，忽略损坏的本机记录")
    func preferenceIsolation() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let project = try PlanFacet.local(Sample.project)
        let memory = try #require(SmartSlotPreference(project: project, home: home, work: .init()))
        #expect(memory.read(defaults: defaults) == nil)
        memory.save(Sample.study, defaults: defaults)
        #expect(memory.read(defaults: defaults) == Sample.study)
        #expect(!memory.key.contains(Sample.project) && !memory.key.contains(home.path))
        let other = try PlanFacet.local(Sample.otherProject)
        let changed = PlanWorkScope(excludedProjects: [other.id])
        #expect(SmartSlotPreference(project: project, home: home, work: changed)?.read(defaults: defaults) == nil)
        #expect(SmartSlotPreference(project: other, home: home, work: .init())?.read(defaults: defaults) == nil)
        #expect(SmartSlotPreference(project: nil, home: home, work: .init()) == nil)
        let corrupted = try JSONEncoder().encode(SmartSlotOptions(minimumMinutes: Int.max))
        defaults.set(corrupted, forKey: memory.key)
        #expect(memory.read(defaults: defaults) == nil)
        memory.save(nil, defaults: defaults)
        #expect(defaults.object(forKey: memory.key) == nil)
    }
}
