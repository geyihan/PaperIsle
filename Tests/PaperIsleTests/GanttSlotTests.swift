import Foundation
import SwiftUI
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图空档与授权边界")
struct GanttSlotTests {
    let day: Date
    let range: DateInterval
    let task = PlanItem(title: "待排", estimatedMinutes: 60)
    init() throws {
        day = try WeekPolicy.decode("2026-12-28")
        range = DateInterval(start: day, end: try WeekPolicy.decode("2027-01-18"))
    }
    func at(_ hour: Int, _ minute: Int = 0, offset: Int = 0) throws -> Date {
        let date = try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: day))
        return try #require(PlanClock(hour: hour, minute: minute).exactDate(on: date))
    }
    func make(_ tasks: [PlanItem] = [], feed: CalendarBusyFeed.Result = .init(status: .ready),
              settings: PlanCapacitySettings = .init(), enabled: Bool = true,
              readable: Bool = true, now: Date? = nil) throws -> GanttSlotPlan {
        try GanttSlotPlan(range: range, now: now ?? day, settings: settings, feed: feed,
                          enabled: enabled, readable: readable, scheduled: tasks, catalog: nil)
    }

    @Test func mergedHalfOpenGaps() throws {
        let feed = CalendarBusyFeed.Result(status: .ready, spans: [
            .init(start: try at(8), end: try at(10), isAllDay: false, title: "隐私"),
            .init(start: try at(9), end: try at(11), isAllDay: false),
            .init(start: day, end: range.end, isAllDay: true)
        ])
        let fixed = PlanItem(title: "已排", planned: day, plannedClock: .init(hour: 11, minute: 0), estimatedMinutes: 60)
        let plan = try make([fixed], feed: feed, settings: .init(dailyWorkMinutes: 240))
        let slots = try plan.slots(for: task)
        #expect(slots.count == GanttSlotPlan.resultLimit)
        #expect(slots.first?.start == (try at(12)))
        #expect(slots.first?.end == (try at(13)))
        #expect(!String(describing: plan).contains("隐私"))
        #expect(try plan.slots(for: fixed).isEmpty)
    }

    @Test func failClosed() throws {
        for status in [CalendarBusyFeed.Status.denied, .missing, .partial, .interrupted, .off] {
            #expect(throws: (any Error).self) { try make(feed: .init(status: status)) }
        }
        let invalid = CalendarBusyFeed.Result(status: .ready, spans: [.init(start: day, end: day, isAllDay: false)])
        #expect(throws: (any Error).self) { try make(feed: invalid) }
        #expect(throws: (any Error).self) { try make(readable: false) }
        let local = try make(feed: invalid, enabled: false, readable: false)
        #expect(!local.usedCalendar)
        #expect(try local.slots(for: task).first?.start == at(9))
    }

    @Test func capacityAndBoundaries() throws {
        let floating = PlanItem(title: "未定时", planned: day)
        for setting in [PlanCapacitySettings(dailyWorkMinutes: 60), .init(mode: .count, dailyCountLimit: 1)] {
            let plan = try make([floating], settings: setting)
            #expect(plan.hasFloatingWork && plan.hasDefaultBlocks)
            #expect(try plan.slots(for: task).first?.start == at(9, offset: 1))
        }
        var candidate = task
        let morning = try make(now: at(9).addingTimeInterval(1))
        candidate.due = try at(10)
        #expect(try morning.slots(for: candidate).isEmpty)
        candidate.due = day
        #expect(try morning.slots(for: candidate).first?.start == at(9, 1))
        #expect(try morning.slots(for: candidate, earliest: at(17, 1)).isEmpty)
        candidate.estimatedMinutes = nil
        #expect(try morning.slots(for: candidate).isEmpty)
        #expect(try morning.slots(for: task, earliest: at(9, offset: GanttSlotPlan.horizon)).isEmpty)
        #expect(try morning.slots(for: task, earliest: at(9, offset: 5)).first?.start == at(9, offset: 7))
    }

    @Test func dependencyAndScope() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let predecessor = PlanItem(title: "已完成", status: .done, completed: day)
        let edge = PlanDependency(predecessorID: predecessor.id, successorID: task.id)
        let blocker = PlanItem(title: "占用", planned: try at(0, offset: 1),
                               plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 30)
        func preview(_ first: PlanItem, projects: Set<String> = []) throws -> GanttSlotChoices {
            try GanttSlotChoices(input: .init(version: UUID(), filter: .init(), enabled: false, visibility: ""),
                projects: projects, range: range, now: day, feed: .init(status: .off), enabled: false,
                readable: false, items: [first, task, blocker], catalog: nil, preferences: .init(),
                dependencies: [edge], archive: .init(home: home))
        }
        let previewed = try preview(predecessor)
        let candidate = try #require(previewed.candidates.first)
        #expect(candidate.id == task.id)
        #expect(try previewed.slots(for: candidate).first?.start == at(9, 30, offset: 1))
        #expect(try preview(predecessor, projects: ["unknown"]).candidates.isEmpty)
        var pending = predecessor
        pending.status = .todo
        pending.completed = nil
        #expect(try preview(pending).candidates.isEmpty)
    }

    @Test func searchAndStaleSuggestions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let project = PlanFacet(id: "local_hidden", path: ["隐藏项目"])
        let hidden = PlanItem(title: "不应出现", project: project, estimatedMinutes: 30)
        let busy = PlanItem(title: "占用", planned: day, project: project,
                            plannedClock: .init(hour: 9, minute: 0), estimatedMinutes: 60)
        let tasks = (0...GanttDependencyChoices.pageSize).map { PlanItem(title: "Task-\($0)", estimatedMinutes: 30) }
        let visibility = try GanttVisibility(hidden: [project.id]).encoded()
        let choices = try GanttSlotChoices(input: .init(version: UUID(), filter: .init(), enabled: false,
            visibility: visibility), projects: [], range: range, now: day, feed: .init(status: .off),
            enabled: false, readable: false, items: tasks + [busy, hidden], catalog: nil, preferences: .init(),
            dependencies: [], archive: .init(home: home))
        #expect(try choices.matching("").count == GanttDependencyChoices.pageSize)
        #expect(try choices.matching("隐藏项目").isEmpty)
        #expect(throws: (any Error).self) { try choices.matching("a\nb") }
        #expect(throws: (any Error).self) { try choices.matching(String(repeating: "a", count: PlanPolicy.maxTitle + 1)) }
        let last = try #require(choices.matching("task-\(GanttDependencyChoices.pageSize)").first)
        #expect(try choices.slots(for: last).first?.start == at(10))
        #expect(try choices.slots(for: last, asOf: at(11, 5)).first?.start == at(11, 5))
        #expect(throws: (any Error).self) {
            try choices.slots(for: .init(task: hidden, deadline: nil, earliest: nil))
        }
    }

    @MainActor @Test func confirmFreshFeedAndRevision() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.save(task, replacing: nil)
        let successor = PlanItem(title: "次日交接", planned: try at(0, offset: 1))
        try store.save(successor, replacing: nil)
        let link = PlanDependency(predecessorID: task.id, successorID: successor.id)
        try store.saveDependencies([link], version: store.generation)
        let archive = GanttLagArchive(home: home)
        let scope = GanttDependencyChoices.Input(version: store.generation, filter: .init(), enabled: false, visibility: "")
        func read(_ events: [CalendarBusySpan] = []) throws -> GanttSlotChoices {
            try GanttSlotChoices(input: scope, projects: [], range: range, now: day,
                feed: .init(status: .ready, spans: events), enabled: true, readable: true,
                items: store.items, catalog: nil, preferences: store.preferences, dependencies: [link], archive: archive)
        }
        let first = try read()
        let row = try #require(first.candidates.first)
        let slots = try first.slots(for: row)
        #expect(slots.count == 1)
        let slot = try #require(slots.first)
        func approval(_ live: GanttSlotChoices) throws -> GanttSlotApproval {
            try GanttSlotApproval(row, slot: slot, asOf: day, displayed: first, refreshed: live, now: day)
        }
        let newBusy = CalendarBusySpan(start: slot.start, end: slot.end, isAllDay: false)
        #expect(throws: (any Error).self) { try approval(read([newBusy])) }
        let approved = try approval(read())
        #expect(throws: (any Error).self) { try approved.save(store: store, current: first.scope, now: slot.end) }
        #expect(throws: (any Error).self) {
            try approved.save(store: store, current: .init(input: scope, projects: ["other"], range: range,
                                                          zone: .current, usesCalendar: true), now: day)
        }
        _ = try archive.set(1, edge: link, replacing: first.lags, store: store)
        let delayed = try read()
        #expect(try delayed.slots(for: #require(delayed.candidates.first)).isEmpty)
        #expect(throws: (any Error).self) { try approved.save(store: store, current: first.scope, now: day) }
        #expect(store.items.first(where: { $0.id == task.id })?.planned == nil)
        _ = try archive.set(0, edge: link, replacing: delayed.lags, store: store)
        let fresh = try read()
        let commit = try GanttSlotApproval(row, slot: slot, asOf: day, displayed: fresh, refreshed: read(), now: day)
        try commit.save(store: store, current: fresh.scope, now: day)
        #expect(throws: (any Error).self) { try commit.save(store: store, current: fresh.scope, now: day) }
        let saved = try #require(PlanStore(home: home).items.first { $0.id == task.id })
        #expect(saved.planned == day)
        #expect(saved.plannedClock == .init(hour: 9, minute: 0))
        #expect(saved.estimatedMinutes == task.estimatedMinutes)
        #expect(store.items.first(where: { $0.id == successor.id })?.planned == successor.planned)
    }

    @Test func dayTimelineAndSlotsUseSameBusyBlocks() throws {
        let active = PlanItem(title: "外部任务", origin: .omniFocus, planned: day,
                              remoteID: "timed", remotePlan: day, estimatedMinutes: 60)
        let source = try at(9).addingTimeInterval(12)
        let directory = OmniCatalog(folders: [], projects: [], taskIDs: ["timed"], parents: [:],
                                    plannedDates: ["timed": source])
        func slots(_ row: PlanItem, candidate: PlanItem) throws -> [DateInterval] {
            let plan = try GanttSlotPlan(range: range, now: day, settings: .init(), feed: .init(status: .off),
                enabled: false, readable: false, scheduled: [row], catalog: directory)
            return try plan.slots(for: candidate)
        }
        #expect(try slots(active, candidate: task).first?.start == at(10, 1))
        var override = active
        override.plannedClock = PlanClock(hour: 11, minute: 0)
        #expect(try slots(override, candidate: task).first?.start == at(9))
        var multiday = active
        multiday.estimatedMinutes = 180
        multiday.durationDays = 3
        #expect(try slots(multiday, candidate: task).first?.start == at(12, 1))
        let brief = PlanItem(title: "短时", estimatedMinutes: 1)
        let fixed = PlanItem(title: "短时占用", planned: day, plannedClock: .init(hour: 9, minute: 0),
                             estimatedMinutes: 1)
        let first = try #require(slots(fixed, candidate: brief).first)
        #expect(first.start == (try at(9, DayTimelineLayout.minBlockMinutes)))
        #expect(first.duration == Double(DayTimelineLayout.minBlockMinutes) * GanttSlotPlan.secondsPerMinute)
    }

    @MainActor @Test func offscreenSheetsAreReadOnlyUntilConfirmation() async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let store = model.plans
        try store.save(task, replacing: nil)
        let long = String(repeating: "标题", count: 90)
        let parent = PlanItem(title: long, planned: day, due: try at(15, offset: 4))
        try store.save(parent, replacing: nil)
        var edges = [PlanDependency]()
        for i in 0..<12 {
            let child = PlanItem(title: long + String(i), planned: day, estimatedMinutes: 30)
            try store.save(child, replacing: nil)
            edges.append(.init(predecessorID: parent.id, successorID: child.id))
        }
        try store.saveDependencies(edges, version: store.generation)
        let version = store.generation, baseline = store.items
        let saved = try #require(baseline.first { $0.id == parent.id })
        let change = try GanttMove(item: saved, target: at(0, offset: 2), version: version, store: store)
        for mode in [ColorScheme.light, .dark] {
            let move = GanttMoveSheet(model: model, change: change, project: long, anchor: GanttScrollAnchor(),
                filter: .init(), projects: [], visibility: "",
                writer: .init(transport: { _ in Issue.record("未确认不能写入"); throw PlanPolicy.invalid }),
                reader: .init(transport: { Issue.record("本机预览不能读取宿主"); throw PlanPolicy.invalid }),
                finish: { _ in Issue.record("不得自动提交") })
            let slots = GanttSlotSheet(store: store, input: .init(version: version, filter: .init(), enabled: false,
                visibility: ""), projects: [], range: range, feed: .init(status: .off), enabled: false,
                readable: false, zone: .current, isCurrent: { true })
            for panel in [AnyView(move), AnyView(slots)] {
                let view = NSHostingView(rootView: panel.environment(\.colorScheme, mode))
                view.setFrameSize(.init(width: 620, height: PlannerLayout.editorHeight))
                view.layoutSubtreeIfNeeded()
                await Task.yield()
                view.layoutSubtreeIfNeeded()
                #expect(view.fittingSize.width > 0 && view.fittingSize.width <= 620)
                #expect(view.fittingSize.height > 0 && view.fittingSize.height <= PlannerLayout.editorHeight)
            }
        }
        #expect(store.generation == version && store.items == baseline)
        #expect(store.dependencies.count == edges.count)
        #expect(!FileManager.default.fileExists(atPath: store.reportHome.appendingPathComponent(GanttLagPolicy.file).path))
    }

    @Test func crossMidnightAndInvalidLoad() throws {
        var previous = PlanItem(title: "跨日", planned: try at(0, offset: -1),
                                plannedClock: .init(hour: 23, minute: 0), estimatedMinutes: 660, durationDays: 1)
        let plan = try make([previous])
        #expect(try plan.slots(for: task).first?.start == at(10))
        previous.estimatedMinutes = Int.max
        #expect(throws: (any Error).self) { try make([previous]) }
    }
}
