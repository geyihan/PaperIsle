import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("周期看板离屏回归")
struct TaskBoardPeriodRenderTests {
    private enum Fixture {
        static let monday = "2020-12-28"
        static let wednesday = 2, friday = 4
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let afternoon = PlanClock(hour: 16, minute: .zero)
        static let minutes = PlanClock.minutesPerHour / 2
        static let learning = "个人学习", work = "项目协作"
        static let course = "练习 Python 装饰器并补充示例"
        static let outline = "整理下周计划", waiting = "等待评审反馈", review = "复核交付清单"
        static let delayed = "复习上周错题", previous = "整理阅读笔记", next = "发布项目周报"
        static let preview = ProcessInfo.processInfo.environment["PAPERISLE_WEEK_PREVIEW"] == "1"
        static let folder = ".build/plan94"
        static let delay = Duration.milliseconds(600)
        static let layouts: [(name: String, unit: TaskBoardPeriod.Unit, subset: TaskBoardPeriod.Subset,
                              size: CGSize, scheme: ColorScheme)] = [
            ("day.png", .day, .period, PlannerLayout.base, .light),
            ("week-minimum.png", .week, .period, PlannerLayout.min, .light),
            ("week.png", .week, .period, PlannerLayout.base, .light),
            ("month-dark.png", .month, .period, PlannerLayout.base, .dark),
            ("month.png", .month, .period, PlannerLayout.max, .light),
            ("done-minimum.png", .day, .done, PlannerLayout.min, .light)
        ]
    }
    private typealias F = Fixture
    private enum Hierarchy {
        static let folder = ".build/boardHierarchy"
        static let layouts: [(name: String, size: CGSize)] = [
            ("board.png", PlannerLayout.base),
            ("board-minimum.png", PlannerLayout.min),
            ("board-guide.png", CGSize(width: PlannerLayout.base.width,
                                       height: PlannerLayout.base.height + PlannerLayout.margin))
        ]
        static let course = "设计写作课程", lesson = "第一课讲义", event = "筹备读书会"
        static let introduction = "设计开场问题", practice = "编写课堂练习", answers = "补充参考答案"
        static let venue = "预订活动场地", equipment = "确认投影设备", check = "复核报名表"
        static let reading = "整理阅读材料"
        static let unexpectedEdit: Testing.Comment = "查看子任务层级不应打开编辑器"
    }

    @Test("跨年周切换周期和已完成筛选，分段学习任务只占一张卡，保留手动列和原始用时")
    func board() async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            try LocalState(examples: false).save(to: files.settings)
        }) { model, _ in
            let store = model.plans
            try #require(!model.omniEnabled && store.reportHome != Desktop.home)
            let monday = try WeekPolicy.decode(F.monday)
            let previous = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
            let observed = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
            let week = PlanFilter(scope: .week, focus: monday)
            let dates = week.dates
            try #require(dates.count == PlanPolicy.weekDays)
            let focus = dates[F.wednesday], next = dates[F.friday]
            let learning = try PlanFacet.local(F.learning), work = try PlanFacet.local(F.work)
            let parts = [
                PlanSchedulePart(day: monday, clock: F.morning, minutes: F.minutes),
                PlanSchedulePart(day: focus, clock: F.morning, minutes: F.minutes),
                PlanSchedulePart(day: focus, clock: F.afternoon, minutes: F.minutes)
            ]
            var course = PlanItem(title: F.course, project: learning, estimatedMinutes: parts.count * F.minutes)
            try course.setScheduleParts(parts)
            let spans = try parts.dropLast().map { part in
                let span = try part.interval()
                return PlanWorkSpan(start: span.start, end: span.end)
            }
            try course.recordWork(.init(kind: .manual, spans: spans))
            let outline = PlanItem(title: F.outline, planned: focus, project: work)
            let waiting = PlanItem(title: F.waiting, planned: focus, project: work)
            let review = PlanItem(title: F.review, planned: focus, project: work)
            let delayed = PlanItem(title: F.delayed, status: .done, planned: previous, completed: focus, project: learning)
            let prior = PlanItem(title: F.previous, status: .done, planned: previous, completed: previous, project: learning)
            let later = PlanItem(title: F.next, status: .done, planned: focus, completed: next, project: work)
            for task in [course, outline, waiting, review, delayed, prior, later] {
                try store.save(task, replacing: nil)
            }

            let items = store.items, version = store.generation
            let archive = TaskBoardArchive(home: store.reportHome)
            let initial = try archive.read()
            var state = initial.state
            for index in state.columns.indices {
                switch state.columns[index].id {
                case .waiting: state.columns[index].positions = [waiting.id]
                case .review: state.columns[index].positions = [review.id]
                case .queue, .doing: break
                }
            }
            let saved = try archive.save(state, replacing: initial, store: store, version: version)
            let scope = try TaskBoardScope(items: items, catalog: nil, version: version, enabled: false,
                                           preferences: store.preferences, filter: week, now: observed)
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            for layout in F.layouts {
                let period = TaskBoardPeriod(unit: layout.unit, focus: focus, subset: layout.subset)
                let result = try TaskBoardProjection(scope: scope, state: saved.state, period: period)
                let completed: [UUID] = switch layout.unit {
                case .day: [delayed.id]
                case .week: [later.id, delayed.id]
                case .month: [delayed.id, prior.id]
                }
                #expect(result.done == completed && result.summary.done == completed.count)
                let shown = result.lanes.flatMap(\.shown)
                let active: Set<UUID> = [course.id, outline.id, waiting.id, review.id]
                #expect(result.summary.total == active.count + completed.count)
                let seconds = layout.unit == .day ? F.minutes * PlanWorkPolicy.secondsPerMinute : course.actualSeconds
                #expect(result.summary.actualSeconds == seconds)
                if layout.subset == .done {
                    #expect(shown.isEmpty && result.onlyFinished)
                } else {
                    #expect(Set(shown) == active && shown.count == active.count)
                    #expect(result.location[course.id] == .doing)
                    #expect(result.location[waiting.id] == .waiting && result.location[review.id] == .review)
                }
                let view = TaskBoardView(model: model, store: store, filter: week, clearSelection: {},
                                         edit: { _ in Issue.record("查看看板不应打开编辑器") }, period: period)
                try await capture(view, size: layout.size, scheme: layout.scheme, defaults: defaults, name: layout.name)
                try archive.check(saved)
                #expect(store.generation == version && store.items == items)
            }
        }
    }

    @Test("交错存放的多级子任务按上级展示，跨列和完成项各自保留，查看层级不改归档")
    func hierarchy() async throws {
        typealias H = Hierarchy
        try await WorkspaceTestStartup.run(prepare: { files in
            try LocalState(examples: false).save(to: files.settings)
        }) { model, _ in
            let store = model.plans
            try #require(!model.omniEnabled && store.reportHome != Desktop.home)
            let monday = try WeekPolicy.decode(F.monday)
            let week = PlanFilter(scope: .week, focus: monday)
            let period = TaskBoardPeriod(unit: .week, focus: monday)
            let observed = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
            let learning = try PlanFacet.local(F.learning), work = try PlanFacet.local(F.work)
            let course = PlanItem(title: H.course, project: learning)
            let lesson = PlanItem(title: H.lesson, project: learning, localParentID: course.id)
            let event = PlanItem(title: H.event, project: work)
            func child(_ title: String, of parent: PlanItem, status: PlanStatus = .todo) -> PlanItem {
                PlanItem(title: title, status: status, planned: monday, completed: status == .done ? monday : nil,
                         project: parent.project, localParentID: parent.id)
            }
            let first = child(H.introduction, of: lesson), other = child(H.venue, of: event)
            let second = child(H.practice, of: lesson), writing = child(H.answers, of: lesson, status: .doing)
            let waiting = child(H.equipment, of: event), review = child(H.check, of: event)
            let finished = child(H.reading, of: lesson, status: .done)
            for item in [course, lesson, event, first, other, second, writing, waiting, review, finished] {
                try store.save(item, replacing: nil)
            }

            let items = store.items, version = store.generation
            let archive = TaskBoardArchive(home: store.reportHome)
            let initial = try archive.read()
            var state = initial.state
            // Pin the interleaved source order so the example does not depend
            // on insertion order, task names or randomly generated IDs.
            let queue = [first.id, other.id, second.id]
            for index in state.columns.indices {
                switch state.columns[index].id {
                case .queue: state.columns[index].positions = queue
                case .waiting: state.columns[index].positions = [waiting.id]
                case .review: state.columns[index].positions = [review.id]
                case .doing: break
                }
            }
            let saved = try archive.save(state, replacing: initial, store: store, version: version)
            let scope = try TaskBoardScope(items: items, catalog: nil, version: version, enabled: false,
                                           preferences: store.preferences, filter: week, now: observed)
            let result = try TaskBoardProjection(scope: scope, state: saved.state, period: period)
            let expected = Set(queue + [writing.id, waiting.id, review.id, finished.id])
            #expect(result.displayed == expected && result.summary.total == expected.count)
            let column = try #require(result.lanes.first { $0.id == .queue })
            #expect(column.outline.rows.map(\.id) == [course.id, lesson.id, first.id, second.id, event.id, other.id])
            #expect(result.completedOutline.rows.map(\.id) == [course.id, lesson.id, finished.id])
            #expect(result.done == [finished.id])
            #expect(result.location[writing.id] == .doing && result.location[waiting.id] == .waiting)
            #expect(result.location[review.id] == .review)
            #expect(queue.allSatisfy { result.location[$0] == .queue })
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            defaults.set(true, forKey: TaskBoardUI.showDoneKey)
            for layout in H.layouts {
                let view = TaskBoardView(model: model, store: store, filter: week, clearSelection: {},
                                         edit: { _ in Issue.record(H.unexpectedEdit) }, period: period)
                try await capture(view, size: layout.size, scheme: .light, defaults: defaults,
                                  name: layout.name, directory: H.folder)
                try archive.check(saved)
                #expect(store.generation == version && store.items == items)
            }
        }
    }

    private func capture(_ view: TaskBoardView, size: CGSize, scheme: ColorScheme,
                         defaults: UserDefaults, name: String, directory: String = Fixture.folder) async throws {
        let viewport = CGSize(width: size.width, height: size.height - PlannerLayout.topHeight - PlannerLayout.footer)
        let host = NSHostingView(rootView: view.background(Ink.sheet).foregroundStyle(Ink.primary)
            .environment(\.paperStyle, .plain).environment(\.colorScheme, scheme).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: viewport),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        if F.preview { try await Task.sleep(for: F.delay) } else { await Task.yield() }
        host.layoutSubtreeIfNeeded()
        #expect(!window.isVisible && host.bounds.size == viewport)
        #expect(host.fittingSize.width <= viewport.width)
        guard F.preview else { return }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name), options: .atomic)
    }
}
