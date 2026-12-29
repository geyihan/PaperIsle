import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("智能排期与冲突界面")
struct SmartPlannerRenderTests {
    private enum Sample {
        static let preview = ProcessInfo.processInfo.environment["PAPERISLE_WEEK_PREVIEW"] == "1"
        static let output = ".build/plan93"
        static let week = "week-conflicts.png", batch = "batch.png", single = "suggestions.png", part = "segment.png"
        static let summary = CGSize(width: PlannerLayout.weekSummaryMinimum, height: 112)
        static let batchSize = CGSize(width: 716, height: 496), singleSize = CGSize(width: 520, height: 492)
        static let partSize = CGSize(width: 740, height: PlannerLayout.editorHeight)
        static let grace = Duration.milliseconds(480), poll = Duration.milliseconds(90)
        static let timeout = Duration.seconds(5)
        static let session = PlanClock.minutesPerHour, half = session / 2
        static let clock = PlanClock(hour: 14, minute: .zero), overlap = PlanClock(hour: 14, minute: half)
        static let monday = 0, wednesday = 2, friday = 4
        static let count = 2
        static let course = "练习 Python 装饰器", meeting = "项目进度沟通"
        static let reading = "阅读与整理学习笔记", outline = "编写周计划", review = "复习例题"
    }
    private typealias S = Sample

    @Test("分段和工作任务发生冲突，周概览与排期预览不改变已记录的投入")
    func views() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans
            let monday = try #require(WeekPolicy.shift(PlanFilter(scope: .week).interval.start, by: WeekPolicy.next))
            let filter = PlanFilter(scope: .week, focus: monday)
            let dates = filter.dates
            try #require(dates.count == PlanPolicy.weekDays)
            let parts = [S.monday, S.wednesday, S.friday].map { index in
                PlanSchedulePart(day: dates[index], clock: S.clock, minutes: S.session,
                                 schedulePinned: index == S.friday ? true : nil)
            }
            var course = PlanItem(title: S.course, estimatedMinutes: parts.count * S.session, actualMinutes: S.half)
            try course.setScheduleParts(parts)
            let job = PlanItem(title: S.meeting, planned: dates[S.wednesday], plannedClock: S.overlap,
                               estimatedMinutes: S.session)
            let tasks = [PlanItem(title: S.reading, estimatedMinutes: S.session * S.count, actualMinutes: S.half),
                         PlanItem(title: S.outline, estimatedMinutes: S.half),
                         PlanItem(title: S.review, due: monday, estimatedMinutes: S.session)]
            for item in [course, job] + tasks { try store.save(item, replacing: nil) }
            let items = store.items, version = store.generation
            let request = PlanRequest(version: version, restricted: false, filter: filter,
                omniEnabled: false, projectDisplay: .automatic, calendarEnabled: false, calendarRevision: UUID(),
                zone: .current, today: monday, timeline: true, backlog: .unscheduled)
            let snapshot = try PlanCalendarSnapshot(request: request, items: items, preferences: store.preferences,
                libraries: [:], catalog: nil, dependencies: [], calendar: .init(status: .off), now: monday)
            let summary = snapshot.weekConflicts
            #expect(summary.count == S.count && summary.coverage == .tasksOnly)
            #expect(summary.first[course.id]?.interval.start == S.overlap.exactDate(on: dates[S.wednesday]))
            let page = snapshot.projection
            let overview = WeekPlanSummary(stats: page.stats, rows: page.rows, start: monday, edit: { _ in },
                dayCapacities: page.dayCapacities, runningIDs: page.runningIDs, today: monday,
                conflicts: summary, selection: .conflicts, onSelect: { _ in }, reflect: {})
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            try await capture(overview, size: S.summary, defaults: defaults, name: S.week)

            let selected = items.filter { $0.planned == nil }
            let input = SmartBatchInput(source: .backlog, day: monday, version: version,
                                        omniEnabled: false, items: selected)
            let draft = SmartBatchPanelDraft(items: selected)
            let plan = try SmartBatchPlan(request: draft.request(for: input), now: monday, feed: .init(status: .off),
                enabled: false, readable: false, items: items, catalog: nil, preferences: store.preferences,
                dependencies: [], archive: .init(home: store.reportHome))
            #expect(plan.count == selected.count)
            let rows = VStack(spacing: MistLayout.gap) {
                SmartBatchCapacity(days: plan.days, includeWeekends: draft.weekends)
                ForEach(plan.rows) { row in
                    SmartBatchTaskRow(input: input, item: row.item, row: row, draft: .constant(draft),
                                      catalog: nil, settings: store.preferences.effectiveCapacity)
                }
            }
            let renderer = ImageRenderer(content: rows.defaultAppStorage(defaults))
            renderer.proposedSize = .init(S.batchSize)
            var measured: CGSize?
            renderer.render { size, _ in measured = size }
            let size = try #require(measured)
            #expect(size.width <= S.batchSize.width && size.height <= S.batchSize.height)
            #expect(size.width > .zero && size.height > .zero)

            // Live sheets consult the test host's calendar configuration independently
            // of SwiftUI app storage. Never change its defaults or exercise a granted source.
            if S.preview && !CalendarBusyFeed.enabled {
                try #require(!model.omniEnabled && store.reportHome != Desktop.home)
                let batch = SmartBatchPanel(model: model, store: store, input: input, cancel: {}, finish: { _ in })
                try await capture(batch, size: S.batchSize, defaults: defaults, name: S.batch)
                let reading = try #require(selected.first { $0.title == S.reading })
                let slot = SmartSlotRequest(item: reading, day: monday, version: version)
                let single = SmartSlotPanel(store: store, request: slot, omniEnabled: false,
                    isCurrent: { !CalendarBusyFeed.enabled }, cancel: {}, commit: { _ in }, commitParts: { _, _ in })
                try await capture(single, size: S.singleSize, defaults: defaults, name: S.single)
                try #require(!CalendarBusyFeed.enabled)
                let original = try #require(items.first { $0.id == course.id })
                let edit = try PlanPartsEditorDraft(original, version: version, settings: store.preferences.effectiveCapacity)
                let target = try #require(parts.first { $0.day == dates[S.wednesday] })
                let sheet = SegmentRescheduleSheet(store: store, omniEnabled: false, saved: { _ in },
                                                   draft: edit, target: target.id)
                try await capture(sheet, size: S.partSize, defaults: defaults, name: S.part)
            }
            #expect(store.generation == version && store.items == items)
        }
    }

    private func capture<V: View>(_ content: V, size: CGSize, defaults: UserDefaults, name: String) async throws {
        let host = NSHostingView(rootView: content.background(Ink.sheet)
            .environment(\.paperStyle, .plain).environment(\.colorScheme, .light).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.size == size && !window.isVisible)
        guard S.preview else { return }
        // Wait for the debounce and two matching frames, bounded for animations.
        let deadline = ContinuousClock.now.advanced(by: S.timeout)
        try await Task.sleep(for: S.grace)
        var previous: Data?
        repeat {
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            if previous == data { break }
            previous = data
            try await Task.sleep(for: S.poll)
        } while ContinuousClock.now < deadline
        let folder = URL(fileURLWithPath: S.output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = try #require(previous)
        try image.write(to: folder.appending(path: name), options: .atomic)
    }
}
