import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("模板库与负载提示界面")
struct PlannerTemplateRenderTests {
    private enum Sample {
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_PHASE_THREE_PREVIEW"] == "1"
        static let directory = ".build/planner-preview"
        static let wait = Duration.milliseconds(230)
        static let views = "views.png", columns = "columns.png", readout = "load.png"
        static let daily = "daily.png"
        static let custom = "每周回顾"
        static let limit = 3, overload = 4, estimate = 240, budget = 180
    }

    @Test("查看两种模板保留现有归档，不自动改动草稿或套用设置")
    func sheets() async throws {
        typealias V = PlannerViewTemplate
        typealias C = TaskBoardColumnTemplate
        typealias UI = PlannerTemplateUI
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlannerTemplateStore<V>(home: home)
        let original = try store.adding(.init(name: Sample.custom, page: .calendar(.review, timeline: false,
            unfinished: false, dailyReview: false), sort: .manual), to: store.read())
        let file = home.appending(path: V.archiveFile)
        let data = try Data(contentsOf: file)
        let views = PlannerTemplateSheet<V>(title: UI.views, hint: UI.viewHelp, home: home,
            captureTitle: UI.captureView, presets: { V.Preset.allCases.map(\.template) }, detail: { $0.detail },
            capture: { _ in Issue.record("不应保存模板"); throw UI.stale },
            apply: { _ in Issue.record("不应自动切换视图") })
        let columns = PlannerTemplateSheet<C>(title: UI.columns, hint: UI.columnHelp, home: home,
            captureTitle: UI.captureColumn, presets: {
                try C.Preset.allCases.map { try C(name: $0.rawValue, state: $0.applying(to: .init())) }
            }, detail: { $0.detail }, capture: { _ in Issue.record("不应保存列模板"); throw UI.stale },
            apply: { _ in Issue.record("不应覆盖列") })
        try await render(views, name: Sample.views)
        try await render(columns, name: Sample.columns)
        #expect(try store.read().values == original.values)
        #expect(try Data(contentsOf: file) == data)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: C.archiveFile).path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: TaskBoardPolicy.file).path))
    }

    @Test("负载读取失败可降级，取消时不发布旧值，超限视图可渲染")
    func load() async throws {
        let failed = try PlannerCapacityReadout.reading { throw PlannerTemplateUI.stale }
        guard case .unavailable = failed else { Issue.record("错误应显示不可用"); return }
        #expect(throws: CancellationError.self) {
            try PlannerCapacityReadout.reading { throw CancellationError() }
        }
        let review = await PlannerCapacityReadout.background { throw PlannerVisibleCapacity.Issue.changedZone }
        guard case .changedZone = review else { Issue.record("应提示时区变化"); return }
        let cancelled = await PlannerCapacityReadout.background { throw CancellationError() }
        guard case .hidden = cancelled else { Issue.record("已取消的负载不应显示"); return }
        let day = DayCapacitySummary(date: PlanPolicy.calendar.startOfDay(for: .now), mode: .hours,
            dailyWorkMinutes: Sample.budget, meetingMinutes: .zero, availableMinutes: Sample.budget,
            scheduledMinutes: Sample.estimate, unestimatedCount: .zero, scheduledCount: Sample.overload,
            dailyCountLimit: Sample.limit)
        let readout = try PlannerCapacityReadout.reading { try PlannerVisibleCapacity(days: [day]) }
        let panel = VStack(alignment: .leading, spacing: MistLayout.gap) {
            readout.indicator
            TaskBoardLaneLoad(count: Sample.overload, limit: Sample.limit, estimate: Sample.estimate)
                .frame(width: TaskBoardUI.regularWidth)
        }.padding(PlannerLayout.margin).mistSheet()
        try await render(panel, name: Sample.readout)
        let detail = PlannerLoadIndicator(load: try PlannerVisibleCapacity(days: [day]))
        try await render(detail.popoverContent.mistSheet(), name: Sample.daily)
    }

    private func render<V: View>(_ view: V, name: String) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.paperTint().environment(\.colorScheme, .light))
        let size = host.fittingSize
        #expect(size.width.isFinite && size.height.isFinite && size.width > .zero && size.height > .zero)
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        await Task.yield()
        if Sample.export { try await Task.sleep(for: Sample.wait) }
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        guard Sample.export else { return }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: Sample.directory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appending(path: name), options: .atomic)
    }
}
