import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("部分已排待排栏离屏回归")
struct WeekRemainderRenderTests {
    private enum Sample {
        static let monday = "2026-12-28", interval = PlanClock.minutesPerHour
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let afternoon = PlanClock(hour: 15, minute: .zero)
        static let evening = PlanClock(hour: 20, minute: .zero)
        static let course = "阅读异步编程章节，整理任务取消与重试的示例"
        static let report = "核对发布清单", outline = "整理课程提纲"
        static let estimate = 180, recorded = 40
        static let today = "today-local.png", previewRows = "next-week.png"
        static let todaySize = CGSize(width: 920, height: 570), batchSize = CGSize(width: 640, height: 270)
        static let project = "个人学习", meeting = "复核本周更新记录", result = "完成练习题"
        static let size = CGSize(width: WeekBacklogModel.railWidth, height: 620)
        static let preview = ProcessInfo.processInfo.environment["PAPERISLE_CONTINUATION_PREVIEW"] == "1"
        static let output = ".build/review096"
        static let light = "remainder-light.png", dark = "remainder-dark.png"
        static let delay = Duration.milliseconds(350)
        static let unexpected: Testing.Comment = "离屏展示不得触发计划操作"
    }
    private typealias S = Sample

    @Test("窄栏容纳四个筛选项以及长标题、在途分段、已投入和未估时")
    func rail() async throws {
        let monday = try WeekPolicy.decode(S.monday)
        let previous = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
        let now = try #require(S.afternoon.exactDate(on: monday))
        var practice = PlanItem(title: S.course, estimatedMinutes: S.estimate, actualMinutes: S.recorded)
        try practice.setScheduleParts([.init(day: previous, clock: S.morning, minutes: S.recorded),
                                       .init(day: monday, clock: S.evening, minutes: S.interval, schedulePinned: true)])
        var report = PlanItem(title: S.report, estimatedMinutes: S.estimate)
        try report.setScheduleParts([.init(day: monday, clock: S.afternoon, minutes: S.interval)])
        var outline = PlanItem(title: S.outline)
        try outline.setScheduleParts([.init(day: monday, clock: S.morning, minutes: S.interval)])
        let tasks = [practice, report, outline]
        let listing = try WeekBacklogModel.listing(in: tasks, weekStart: monday, today: now, filter: .partial,
            catalog: nil, preferences: .init(), planFilter: .init(scope: .week, focus: monday))
        try #require(listing.remainders.count == tasks.count)
        let view = WeekBacklogRail(presentBatch: { _ in Issue.record(S.unexpected) },
            items: tasks, remainders: listing.remainders, filter: .constant(.partial), query: .constant(""),
            today: now, catalog: nil, timeIndex: .init(items: tasks, catalog: nil, dependencies: []),
            dragAccess: .init(catalog: nil, items: tasks), dragSession: UUID(), storeGeneration: UUID(),
            onDragStart: { _ in Issue.record(S.unexpected) }, addUnscheduled: { Issue.record(S.unexpected) },
            edit: { _ in Issue.record(S.unexpected) }, close: { Issue.record(S.unexpected) },
            gridDefaultMinutes: PlanCapacitySettings.defaultBlock)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for scheme in [ColorScheme.light, .dark] {
            try await capture(view, size: S.size, name: scheme == .dark ? S.dark : S.light, scheme: scheme, defaults: defaults)
        }
    }

    @Test("未启用外部服务时在同一张清单展示工作与学习，复盘排期保留分段和原有估时")
    func continuity() async throws {
        let home = try CompleteAwaitTests.home()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: home)
        }
        let store = PlanStore(home: home)
        let now = Date.now, calendar = PlanPolicy.calendar
        let day = calendar.startOfDay(for: now)
        let prior = try #require(calendar.date(byAdding: .day, value: WeekPolicy.prior, to: day))
        let project = try PlanFacet.local(S.project)
        var course = PlanItem(title: S.course, project: project, estimatedMinutes: S.estimate)
        try course.setScheduleParts([.init(day: day, clock: S.morning, minutes: S.interval),
                                     .init(day: day, clock: S.evening, minutes: S.interval)])
        for item in [course, PlanItem(title: S.report, planned: day),
                     PlanItem(title: S.meeting, planned: prior),
                     PlanItem(title: S.result, status: .done, planned: day, completed: now, project: project)] {
            try store.save(item, replacing: nil)
        }
        let version = store.generation
        let page = OmniTodayView(store: store, filter: .constant(.init()), scope: .constant(.all),
            created: .constant(nil), completion: .disabled,
            edit: { _ in Issue.record(S.unexpected) }, toggle: { _ in Issue.record(S.unexpected) },
            write: { _ in Issue.record(S.unexpected) }, locate: { _ in Issue.record(S.unexpected) },
            read: { Issue.record(S.unexpected) }, open: { _ in Issue.record(S.unexpected) },
            reveal: { _ in Issue.record(S.unexpected) })
        try await capture(page, size: S.todaySize, name: S.today, scheme: .light, defaults: defaults)

        let monday = try WeekPolicy.decode(S.monday)
        let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        let reference = try #require(S.afternoon.exactDate(on: monday))
        var study = PlanItem(title: S.course, estimatedMinutes: S.estimate, actualMinutes: S.recorded)
        try study.setScheduleParts([.init(day: monday, clock: S.morning, minutes: S.recorded),
                                    .init(day: next, clock: S.evening, minutes: S.interval, schedulePinned: true)])
        let report = PlanItem(title: S.report, planned: next, estimatedMinutes: S.interval)
        let input = SmartBatchInput(source: .nextWeek, day: next, version: version, omniEnabled: false,
                                    items: [study, report], now: reference)
        let draft = SmartBatchPanelDraft(input: input)
        let amount = S.estimate - S.recorded - S.interval
        let slot = DateInterval(start: try #require(S.morning.exactDate(on: next)),
                                duration: TimeInterval(amount * PlanWorkPolicy.secondsPerMinute))
        let row = SmartBatchPlan.Row(item: study, slots: [slot], reason: nil, usedDefault: false)
        let rows = VStack(alignment: .leading, spacing: MistLayout.interval) {
            SmartBatchTaskRow(input: input, item: study, row: row, draft: .constant(draft), catalog: nil, settings: .init())
            Divider()
            SmartBatchTaskRow(input: input, item: report, row: nil, draft: .constant(draft), catalog: nil, settings: .init())
        }.padding()
        try await capture(rows, size: S.batchSize, name: S.previewRows, scheme: .light, defaults: defaults)
        #expect(draft.selected == [study.id] && store.generation == version)
    }

    private func capture<V: View>(_ view: V, size: CGSize, name: String, scheme: ColorScheme,
                                  defaults: UserDefaults) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Ink.sheet).foregroundStyle(Ink.primary)
            .environment(\.paperStyle, .plain).environment(\.colorScheme, scheme).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        if S.preview { try await Task.sleep(for: S.delay) } else { await Task.yield() }
        host.layoutSubtreeIfNeeded()
        #expect(!window.isVisible && host.bounds.size == size)
        #expect(host.fittingSize.width <= size.width)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard S.preview else { return }
        let folder = URL(fileURLWithPath: S.output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name), options: .atomic)
    }
}
