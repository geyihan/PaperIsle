import AppKit
import IsleCore
import Observation
import os
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("知识库主页中的计划视图")
struct PlannerHomeRenderTests {
    private enum Sample {
        static let project = "示例项目", learning = "个人学习"
        static let longTerm = "每周练习口语", estimate = 180, minutes = 30
        static let practice = PlanClock(hour: 10, minute: .zero)
        static let review = PlanClock(hour: 17, minute: .zero)
        static let previous = -8, tomorrow = 1
        static let tasks: [(String, String, PlanQuadrant, PlanStatus)] = [
            ("整理评审意见", project, .q1, .todo),
            ("复习课程笔记", learning, .q2, .doing),
            ("准备练习材料", learning, .q2, .done)
        ]
        static let timeout = Duration.seconds(10), step = Duration.milliseconds(10)
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_HOME_PREVIEW"] == "1"
        static let settle = Duration.milliseconds(600), folder = ".build/review100"
        static let board = "task-board.png", narrow = "task-board-minimum.png"
        static let quadrants = "quadrants.png", calendar = "calendar.png", today = "today.png"
        static let compactToday = "today-minimum.png", progress = "progress.png"
        static let targets = "weekly-goals.png", reviewPanel = "missed-part.png"
        static let evening = PlanClock(hour: PlanClock.maxHour, minute: PlanClock.maxMinute)
        static let panelSize = CGSize(width: 716, height: 496)
        static let summary = "完成基础练习", next = "继续部署实验"
    }

    @Test("从主页直达看板、缩放窗口并切换四象限与日历，保留同一计划会话，返回时卸载")
    func navigation() async throws {
        try #require(!CalendarBusyFeed.enabled)
        try await WorkspaceTestStartup.run { files in
            var state = LocalState(examples: false)
            state.appearance = .firstRun
            try state.save(to: files.settings)
        } operation: { model, _ in
            let store = model.plans
            try #require(!model.omniEnabled && store.reportHome != Desktop.home)
            let directory = try PlanQuadrantDirectory(items: [], preferences: store.preferences,
                                                       catalog: nil, filter: PlanFilter())
            try store.configure(directory.binding(directory.defaults, to: store.preferences))
            let day = PlanPolicy.calendar.startOfDay(for: .now)
            if Sample.export {
                var preferences = store.preferences
                preferences.capacitySettings = PlanCapacitySettings(workdayEnd: Sample.evening)
                preferences.weeklyProjectGoals = [try PlanFacet.local(Sample.learning).id: Sample.estimate,
                                                  try PlanFacet.local(Sample.project).id: Sample.minutes]
                try store.configure(preferences)
            }
            for (title, project, quadrant, status) in Sample.tasks {
                var task = PlanItem(title: title, status: status, planned: day,
                                    completed: status == .done ? day : nil,
                                    project: try .local(project), tags: [try .local(quadrant.title)])
                if quadrant == .q2 && status == .doing {
                    let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.tomorrow, to: day))
                    task.estimatedMinutes = Sample.estimate
                    try task.setScheduleParts([
                        .init(day: day, clock: Sample.practice, minutes: Sample.minutes),
                        .init(day: next, clock: Sample.review, minutes: Sample.minutes)
                    ])
                    let earlier = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.previous, to: day))
                    let session = try PlanSchedulePart(day: earlier, clock: Sample.practice, minutes: Sample.minutes).interval()
                    try task.recordWork(.init(kind: .manual, spans: [.init(start: session.start, end: session.end)]))
                }
                try store.save(task, replacing: nil)
            }
            var future = PlanItem(title: Sample.longTerm, project: try .local(Sample.learning),
                                  tags: [try .local(PlanQuadrant.q2.title)])
            future.estimatedMinutes = Sample.minutes
            try store.save(future, replacing: nil)
            let learning = try #require(store.items.first { $0.status == .doing })
            _ = try store.recordProgress(.init(item: learning, version: store.generation),
                                         summary: Sample.summary, next: Sample.next, omniEnabled: false, now: .now)
            let items = store.items, preferences = store.preferences
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            defaults.set(PlannerHomePins(PlannerHomeLink.allCases).encoded, forKey: PlannerHomeLink.storageKey)
            let host = NSHostingView(rootView: RootView(model: model).defaultAppStorage(defaults)
                .environment(\.colorScheme, .light))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: Desktop.launchSize),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            defer { window.contentView = nil; window.close() }

            @MainActor func check(_ section: PlanCenter.Section?, size: CGSize, preview: String? = nil,
                                  surface: PlanDerivedCache.Surface? = nil) async throws {
                window.setContentSize(size)
                let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: Sample.step)
                    host.layoutSubtreeIfNeeded()
                    if model.plannerVisible == (section != nil), model.plannerHomeSection == section,
                       host.bounds.size == size {
                        guard let surface else { break }
                        if await store.derivedCache.consumers.contains(surface) { break }
                    }
                    try #require(ContinuousClock.now < deadline)
                } while true
                try #require(model.panel == nil && window.attachedSheet == nil && !window.isVisible)
                if Sample.export, let preview {
                    try await Task.sleep(for: Sample.settle)
                    host.layoutSubtreeIfNeeded()
                    try capture(host, name: preview)
                }
            }

            try await check(nil, size: Desktop.launchSize)
            model.openPlannerHome(.taskBoard)
            try await check(.taskBoard, size: Desktop.launchSize, preview: Sample.board, surface: .taskBoard)
            let sharedCache = store.derivedCache
            #expect(model.planner.hostWindow === window && !model.plannerHomeHasSheet)
            try await model.planner.planWrites.run {
                #expect(model.plannerHomeLocked)
                model.openPlannerHome(.calendar)
                #expect(!model.closePlannerHome())
                #expect(model.plannerHomeSection == .taskBoard)
            }
            #expect(!model.plannerHomeLocked)

            // A transient unmount cancels foreground refresh even when the new view appears in the same frame.
            let interrupted = OSAllocatedUnfairLock(initialState: false)
            let visible = withObservationTracking {
                model.plannerVisible
            } onChange: {
                interrupted.withLock { $0 = true }
            }
            try #require(visible)
            try await check(.taskBoard, size: Desktop.minSize, preview: Sample.narrow)
            try await check(.taskBoard, size: Desktop.launchSize)
            model.openPlannerHome(.quadrants)
            try await check(.quadrants, size: Desktop.launchSize, preview: Sample.quadrants, surface: .quadrants)
            model.openPlannerHome(.calendar)
            try await check(.calendar, size: Desktop.launchSize, preview: Sample.calendar, surface: .calendar)
            model.openPlannerHome(.gantt)
            try await check(.gantt, size: Desktop.launchSize, surface: .gantt)
            // Unlike projection fixtures, each real view must request the same
            // store-owned semantics without a caller manually injecting them.
            if day == PlanPolicy.calendar.startOfDay(for: .now) {
                #expect(store.derivedCache === sharedCache)
                #expect(await sharedCache.builds == 1)
            }
            model.openPlannerHome(.today)
            try await check(.today, size: Desktop.launchSize, preview: Sample.today)
            try await check(.today, size: Desktop.minSize, preview: Sample.compactToday)
            try await check(.today, size: Desktop.launchSize)
            #expect(!interrupted.withLock { $0 })
            try #require(model.closePlannerHome())
            try await check(nil, size: Desktop.launchSize)
            #expect(interrupted.withLock { $0 })
            if Sample.export {
                let sample = try #require(items.first { $0.latestProgress != nil })
                let editor = NSHostingView(rootView: PlanProgressSheet(
                    model: model, request: .init(item: sample, version: store.generation),
                    arrange: { _ in }, detail: { _ in }).defaultAppStorage(defaults).environment(\.colorScheme, .light))
                window.setContentSize(editor.fittingSize)
                window.contentView = editor
                try await Task.sleep(for: Sample.settle)
                editor.layoutSubtreeIfNeeded()
                try capture(editor, name: Sample.progress)
                let week = PlanFilter(scope: .week, focus: day).interval.start
                let targets = NSHostingView(rootView: ProjectWeeklyGoalPanel(store: store, start: week, omniEnabled: false)
                    .defaultAppStorage(defaults).environment(\.colorScheme, .light))
                window.setContentSize(targets.fittingSize)
                window.contentView = targets
                try await Task.sleep(for: Sample.settle)
                targets.layoutSubtreeIfNeeded()
                try capture(targets, name: Sample.targets)
                let part = try #require(learning.scheduleParts?.first)
                let review = try MissedPartReview(item: sample, partID: part.id, day: day, version: store.generation,
                                                  now: try part.interval().end)
                let panel = NSHostingView(rootView: MissedPartPanel(request: review, current: true,
                    submit: { _ in }, cancel: {}).background(Ink.sheet).foregroundStyle(Ink.primary)
                    .environment(\.colorScheme, .light))
                window.setContentSize(Sample.panelSize)
                window.contentView = panel
                try await Task.sleep(for: Sample.settle)
                panel.layoutSubtreeIfNeeded()
                try capture(panel, name: Sample.reviewPanel)
            }
            #expect(!model.editingPlan && store.items == items && store.preferences == preferences)
        }
    }

    private func capture(_ host: NSView, name: String) throws {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let folder = URL(fileURLWithPath: Sample.folder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name), options: .atomic)
    }
}
