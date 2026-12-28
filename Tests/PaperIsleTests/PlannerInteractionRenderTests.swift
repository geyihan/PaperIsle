import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("时间网格和侧栏布局")
struct PlannerInteractionRenderTests {
    private enum Fixture {
        static let date = "2026-12-21"
        static let project = "个人学习", tag = "练习"
        static let lessons = ["阅读与摘记", "语法练习", "项目演练", "整理错题", "复习笔记", "口语练习", "一周复盘"]
        static let backlog = ["整理读书笔记", "完成课后练习", "回顾本周错题"]
        static let startHours = [9, 10, 9, 11, 10, 9, 11]
        static let duration = 60, completed = 2, running = 4
        static let segmented = "Python 装饰器", otherProject = "项目协作", meeting = "整理项目纪要"
        static let reservations = [(0, 40), (2, 60), (5, 80)]
        static let segmentHour = 13, reviewHour = 15
        static let progress = "已整理基础示例，下次继续练习带参数的装饰器。"
        static let progressView = "project-progress.png"
        static let progressSize = CGSize(width: 710, height: 536)
        static let width: CGFloat = 1310, height: CGFloat = 760
        static let mode = "PaperIsle.week.mode", rail = "PaperIsle.week.backlogOpen"
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_WEEK_PREVIEW"] == "1"
        static let folder = ".build/planner-next", grid = "time-grid.png", inspector = "details.png"
        static let delay = Duration.milliseconds(600)
    }

    private enum InspectorSample {
        static let folder = ".build/plan92", board = "task-board.png"
        static let emptyBoard = "task-board-empty.png", hiddenBoard = "task-board-hidden.png"
        static let narrowBoard = "task-board-narrow.png"
        static let completedTitle = "复习学习笔记"
        static let layoutTimeout = Duration.seconds(5), layoutStep = Duration.milliseconds(10)
        static let layouts: [(name: String, size: CGSize)] = [
            ("inspector-minimum.png", PlannerLayout.min),
            ("inspector-compact.png", CGSize(width: 1_084, height: 656)),
            ("inspector-wide.png", CGSize(width: 1_412, height: 780))
        ]
        static let date = "2026-12-28"
        static let title = "整理示例项目的交付检查清单", taskID = "previewTask"
        static let projectID = "previewProject", project = "版本交付"
        static let folderID = "previewFolder", folderName = "示例项目"
        static let estimate = 90
        static let start = PlanClock(hour: 11, minute: .zero)
        static let deadline = PlanClock(hour: 12, minute: 30)
    }

    @Test("待排栏和详情在隔离工作区渲染，不自动改动学习任务")
    func panes() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let start = try WeekPolicy.decode(Fixture.date)
            let filter = PlanFilter(scope: .week, focus: start)
            let project = try PlanFacet.local(Fixture.project)
            let tag = try PlanFacet.local(Fixture.tag)
            for (index, day) in filter.dates.enumerated() {
                let finished = index < Fixture.completed
                let status: PlanStatus = finished ? .done : index < Fixture.running ? .doing : .todo
                let item = PlanItem(title: Fixture.lessons[index], status: status, planned: day,
                                    completed: finished ? day : nil, project: project, tags: [tag],
                                    plannedClock: .init(hour: Fixture.startHours[index], minute: .zero),
                                    estimatedMinutes: Fixture.duration)
                try model.plans.save(item, replacing: nil)
            }
            for task in Fixture.backlog {
                try model.plans.save(PlanItem(title: task, project: project, tags: [tag]), replacing: nil)
            }
            let parts = Fixture.reservations.map { offset, minutes in
                PlanSchedulePart(day: filter.dates[offset], clock: .init(hour: Fixture.segmentHour, minute: .zero),
                                 minutes: minutes)
            }
            var task = PlanItem(title: Fixture.segmented, status: .doing, project: project, tags: [tag],
                                note: Fixture.progress, estimatedMinutes: parts.reduce(.zero) { $0 + $1.minutes })
            try task.setScheduleParts(parts)
            let first = try #require(parts.first).interval()
            try task.recordWork(.init(kind: .focus, spans: [.init(start: first.start, end: first.end)]))
            try model.plans.save(task, replacing: nil)
            let other = PlanItem(title: Fixture.meeting, planned: start, project: try .local(Fixture.otherProject),
                                 plannedClock: .init(hour: Fixture.reviewHour, minute: .zero),
                                 estimatedMinutes: Fixture.duration)
            try model.plans.save(other, replacing: nil)
            let before = model.plans.items
            let prefs = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: prefs))
            defer { defaults.removePersistentDomain(forName: prefs) }
            defaults.set(PlanRequest.weekGrid, forKey: Fixture.mode)
            defaults.set(true, forKey: Fixture.rail)
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            let size = CGSize(width: Fixture.width, height: Fixture.height)
            let planner = PlanCenter(model: model, size: size, filter: filter)
            let inspector = PlanTaskInspectorState()
            let study = try #require(before.first { $0.id == task.id })
            inspector.open(study, model: model)
            let pane = PlanTaskInspector(model: model, state: inspector, more: { _ in },
                                         write: { _ in }, saved: { _ in }, suggest: { _ in })
            if Fixture.export {
                try await capture(planner, size: size, defaults: defaults, name: Fixture.grid)
                let progress = PlanProjectProgressView(store: model.plans, filter: filter, omniEnabled: false,
                                                       edit: { _ in })
                try await capture(progress, size: Fixture.progressSize, defaults: defaults, name: Fixture.progressView)
                try await capture(pane, size: .init(width: PlanTaskInspector.width, height: Fixture.height),
                                  defaults: defaults, name: Fixture.inspector)
            } else {
                let renderer = ImageRenderer(content: pane.defaultAppStorage(defaults))
                let bounds = CGSize(width: PlanTaskInspector.width, height: PlannerLayout.min.height)
                renderer.proposedSize = .init(bounds)
                var rendered: CGSize?
                renderer.render { measured, _ in rendered = measured }
                #expect(rendered == bounds)
            }
            #expect(!inspector.dirty && model.plans.items == before)
        }
    }

    @Test("任务详情始终占用独立宽度，只有较窄的内容区域需要水平滚动")
    func splitWidths() {
        for layout in InspectorSample.layouts {
            let width = layout.size.width
            let opened = PlannerSplit(width: width, inspecting: true, calendar: true)
            #expect(opened.viewportWidth + PlanTaskInspector.width == width)
            #expect(opened.contentWidth >= PlannerLayout.weekSummaryMinimum + PlannerLayout.margin * 2)
            #expect(opened.scrolls == (width == PlannerLayout.min.width))
            let usable = opened.viewportWidth - PlannerLayout.margin * 2
            if opened.scrolls {
                let visible = usable * CGFloat(PlanPolicy.weekDays) / opened.weekWidth
                #expect(visible == visible.rounded() && visible > .zero)
            } else {
                #expect(opened.weekWidth == usable)
            }
            let closed = PlannerSplit(width: width, inspecting: false, calendar: true)
            #expect(closed.viewportWidth == width && !closed.scrolls)
        }
    }

    private struct PaneProbe: View {
        @UIState private var identity = UUID()
        @Environment(\.isScrollEnabled) private var scrolling
        let split: PlannerSplit
        let report: (UUID, PlannerSplit, Bool) -> Void

        var body: some View {
            ScrollView { Text(InspectorSample.title) }
                .onChange(of: split, initial: true) { _, current in
                    report(identity, current, scrolling)
                }
        }
    }

    @Test("打开和关闭详情跨过滚动阈值时，保留看板的本机视图状态和内层滚动")
    func paneLifetime() async throws {
        let size = PlannerLayout.base
        let normal = PlannerSplit(width: size.width, inspecting: false, calendar: false)
        let narrow = PlannerSplit(width: size.width, inspecting: true, calendar: false)
        try #require(!normal.scrolls && narrow.scrolls)
        var identities = Set<UUID>()
        var observed: PlannerSplit?
        @MainActor func root(_ split: PlannerSplit) -> some View {
            let probe = PaneProbe(split: split) { id, layout, scrolling in
                identities.insert(id)
                observed = layout
                #expect(scrolling)
            }
            return PlannerWorkPane(split: split, content: probe)
                .frame(width: split.viewportWidth, height: size.height)
        }
        let host = NSHostingView(rootView: root(normal))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for split in [normal, narrow, normal] {
            host.rootView = root(split)
            let deadline = ContinuousClock.now.advanced(by: InspectorSample.layoutTimeout)
            while observed != split, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                if observed != split { try await Task.sleep(for: InspectorSample.layoutStep) }
            }
            try #require(observed == split)
        }
        #expect(identities.count == 1)
    }

    @Test("周任务列打开有精确时刻的外部任务，窄屏和宽屏均不改写副本")
    func weeklyInspector() async throws {
        typealias Sample = InspectorSample
        guard Fixture.export else { return }
        // Use the ordinary inspection deep link with an offline directory. No sync or calendar access.
        try await WorkspaceTestStartup.run(prepare: { files in
            var state = LocalState(examples: false)
            var extensions = ExtensionPreferences()
            extensions.set(.omniFocus, enabled: true)
            state.extensions = extensions
            try state.save(to: files.settings)
        }) { model, _ in
            try #require(model.omniEnabled && model.extensions.refresh == .manual)
            let day = try WeekPolicy.decode(Sample.date)
            let start = try #require(Sample.start.exactDate(on: day))
            let due = try #require(Sample.deadline.exactDate(on: day))
            let project = PlanFacet(id: Sample.projectID, path: [Sample.folderName, Sample.project])
            let record = OmniPlanRecord(id: Sample.taskID, title: Sample.title, project: project, tags: [],
                                        planned: start, due: due, completed: nil, status: .open)
            let catalog = OmniCatalog(
                folders: [.init(id: Sample.folderID, name: Sample.folderName, parentID: nil)],
                projects: [.init(id: project.id, name: project.name, folderID: Sample.folderID, status: .active)],
                taskIDs: [record.id], parents: [:], tags: [], plannedDates: [record.id: start], displayOnly: [],
                completionStates: [record.id: .init(repeating: false, past: false, modified: nil)],
                taskMeta: [record.id: .init(estimatedMinutes: Sample.estimate, availability: .available)])
            try model.plans.mergeSnapshot(.init(items: [record], catalog: catalog), links: [], at: start)
            var preferences = model.plans.preferences
            preferences.group = .project
            try model.plans.configure(preferences)
            let selected = try #require(model.plans.items.first { $0.remoteID == record.id })
            let version = model.plans.generation
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            defaults.set(false, forKey: Fixture.rail)
            for layout in Sample.layouts {
                model.planner.inspectionID = selected.id
                let planner = PlanCenter(model: model, seed: selected, size: layout.size,
                                         filter: .init(scope: .week, focus: day))
                try await capture(planner, size: layout.size, defaults: defaults,
                                  name: layout.name, output: Sample.folder)
                #expect(model.plans.generation == version && model.plans.items == [selected])
            }
            @MainActor func board(_ source: PlanOrigin? = nil) -> some View {
                TaskBoardView(model: model, store: model.plans, filter: .init(scope: .week, focus: day, source: source),
                              clearSelection: {}, edit: { _ in }, period: .init(focus: day)).background(Ink.sheet)
            }
            try await capture(board(.local), size: PlannerLayout.base, defaults: defaults,
                              name: Sample.emptyBoard, output: Sample.folder)
            let completed = PlanItem(title: Sample.completedTitle, status: .done, planned: day,
                                     completed: day, project: try .local(Fixture.project))
            try model.plans.save(completed, replacing: nil)
            let before = model.plans.items, boardVersion = model.plans.generation
            try await capture(board(), size: PlannerLayout.base, defaults: defaults,
                              name: Sample.board, output: Sample.folder)
            try await capture(board(.local), size: PlannerLayout.min, defaults: defaults,
                              name: Sample.narrowBoard, output: Sample.folder)
            defaults.set(false, forKey: TaskBoardUI.showDoneKey)
            try await capture(board(.local), size: PlannerLayout.min, defaults: defaults,
                              name: Sample.hiddenBoard, output: Sample.folder)
            #expect(model.plans.generation == boardVersion && model.plans.items == before)
        }
    }

    private func capture<V: View>(_ view: V, size: CGSize, defaults: UserDefaults, name: String,
                                  output: String = Fixture.folder) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .environment(\.paperStyle, .plain).environment(\.colorScheme, .light).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: Fixture.delay)
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.size == size && !window.isVisible)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }
}
