import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("周计划概览和七日列")
struct WeekPlanRenderTests {
    private enum Fixture {
        static let monday = DateComponents(year: 2026, month: 12, day: 21)
        static let counts = [3, 3, 3, 3, 3, 3, 1]
        static let running = 9
        static let waiting = 10
        static let title = "课程练习 第"
        static let course = "课程"
        static let review = "复盘"
        static let reviewTitle = "整理本周笔记"
        static let height: CGFloat = 576
        static let lightWidth: CGFloat = 1180
        static let darkWidth: CGFloat = 840
        static let depth = 8
        static let channels = 4
        static let available = 360, planned = 60, meeting = 30
        static let countLimit = 6
        static let standard = 1, retina = 2
        static let lightFile = "week-preview.png", darkFile = "week-dark.png", retinaFile = "week-retina.png"
        static let output = ".build/plan-dev"
        static let export = ProcessInfo.processInfo.environment["PAPERISLE_WEEK_PREVIEW"] == "1"
    }

    @Test("只有未估时任务时悬停查看负荷，已有估时、会议、按件或超载时常显")
    func capacityVisibility() throws {
        let monday = try #require(PlanPolicy.calendar.date(from: Fixture.monday))
        func capacity(_ mode: PlanCapacitySettings.Mode = .hours, planned: Int = .zero,
                      meetings: Int = .zero, available: Int = Fixture.available) -> DayCapacitySummary {
            DayCapacitySummary(date: monday, mode: mode, dailyWorkMinutes: Fixture.available,
                               meetingMinutes: meetings, availableMinutes: max(.zero, available - meetings),
                               scheduledMinutes: planned, unestimatedCount: 1, scheduledCount: 1,
                               dailyCountLimit: Fixture.countLimit)
        }
        #expect(!WeekPlanStyle.showsCapacity(capacity()))
        #expect(WeekPlanStyle.showsCapacity(capacity(.count)))
        #expect(WeekPlanStyle.showsCapacity(capacity(planned: Fixture.planned)))
        #expect(WeekPlanStyle.showsCapacity(capacity(meetings: Fixture.meeting)))
        #expect(WeekPlanStyle.showsCapacity(capacity(available: .zero)))
    }

    @Test("19 项任务在浅色宽屏和深色窄屏中保留周统计及全部七天")
    func weekColumns() async throws {
        let calendar = PlanPolicy.calendar
        let monday = try #require(calendar.date(from: Fixture.monday))
        let today = try #require(calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: monday))
        let course = try PlanFacet.local(Fixture.course), reviewTag = try PlanFacet.local(Fixture.review)
        var tasks = [PlanItem]()
        var number = 0
        for (offset, count) in Fixture.counts.enumerated() {
            let date = try #require(calendar.date(byAdding: .day, value: offset, to: monday))
            let review = offset == Fixture.counts.indices.last
            let items = (0..<count).map { _ in
                number += 1
                return PlanItem(title: review ? Fixture.reviewTitle : Fixture.title + String(number) + "节",
                                status: number <= Fixture.running ? .doing : .todo, planned: date,
                                original: date, tags: [review ? reviewTag : course])
            }
            tasks.append(contentsOf: items)
        }
        let page = try PlanProjection.make(items: tasks, preferences: .init(), filter: .init(scope: .week, focus: monday))
        let days = page.days, items = page.rows, stats = page.stats
        #expect(page.dayCapacities.count == PlanPolicy.weekDays)
        #expect(days.count == PlanPolicy.weekDays && days.map(\.stats.total) == Fixture.counts)
        #expect(stats.finished == .zero && stats.total == Fixture.running + Fixture.waiting)
        #expect(stats.running == Fixture.running && stats.waiting == Fixture.waiting)

        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let board = VStack(spacing: WeekPlanStyle.sectionGap) {
            WeekPlanSummary(stats: stats, rows: items, start: monday, edit: { _ in },
                            dayCapacities: page.dayCapacities, today: today, onSelect: { _ in }, reflect: {})
            PlanCalendarView(scope: .week, days: days, focus: monday, today: today, group: .tag,
                             selectDay: { _ in }, add: { _ in }, edit: { _ in }, toggle: { _ in }, reveal: { _ in },
                             dayCapacities: page.dayCapacities, availabilities: page.availabilities)
        }
        .background(Ink.sheet)
        .environment(\.paperStyle, .plain)
        .defaultAppStorage(defaults)
        for scheme in [ColorScheme.light, .dark] {
            let size = NSSize(width: scheme == .light ? Fixture.lightWidth : Fixture.darkWidth, height: Fixture.height)
            let host = NSHostingView(rootView: board.frame(width: size.width, height: size.height)
                .environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.size == size && !window.isVisible)
            // Render independently of the screen, with an optional high-resolution export.
            let scales = Fixture.export && scheme == .light ? [Fixture.standard, Fixture.retina] : [Fixture.standard]
            for scale in scales {
                let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                    pixelsHigh: Int(size.height) * scale, bitsPerSample: Fixture.depth, samplesPerPixel: Fixture.channels,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: .zero, bitsPerPixel: .zero))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if Fixture.export {
                    let folder = URL(fileURLWithPath: Fixture.output, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    let filename = scheme == .dark ? Fixture.darkFile
                        : (scale == Fixture.retina ? Fixture.retinaFile : Fixture.lightFile)
                    try data.write(to: folder.appendingPathComponent(filename), options: .atomic)
                }
            }
        }
    }
}
