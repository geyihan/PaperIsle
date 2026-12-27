import AppKit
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
        static let width: CGFloat = 1310, height: CGFloat = 760
        static let mode = "PaperIsle.week.mode", rail = "PaperIsle.week.backlogOpen"
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_WEEK_PREVIEW"] == "1"
        static let folder = ".build/planner-next", grid = "time-grid.png", inspector = "details.png"
        static let delay = Duration.milliseconds(600)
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
            let study = try #require(before.first { $0.status == .doing })
            inspector.open(study, model: model)
            let pane = PlanTaskInspector(model: model, state: inspector, focus: { _ in }, more: { _ in },
                                         write: { _ in }, saved: { _ in }, suggest: { _ in })
            if Fixture.export {
                try await capture(planner, size: size, defaults: defaults, name: Fixture.grid)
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

    private func capture<V: View>(_ view: V, size: CGSize, defaults: UserDefaults, name: String) async throws {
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
        let folder = URL(fileURLWithPath: Fixture.folder, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }
}
