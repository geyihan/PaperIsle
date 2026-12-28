import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("统一周复盘离屏回归")
struct WeekVarianceRenderTests {
    private typealias Section = WeekVariancePanel.Section
    private enum Fixture {
        static let monday = "2026-12-28"
        static let tuesday = 1, wednesday = 2, friday = 4
        static let start = PlanClock(hour: 9, minute: .zero)
        static let part = 30, session = 45, estimate = 90, thisWeek = 135
        static let learning = "个人学习", work = "版本协作"
        static let course = "练习 Swift 并发编程，整理异步任务取消与重试的示例"
        static let delivery = "复核发布清单", moved = "整理课程笔记"
        static let names: [Section: String] = [.effort: "effort", .estimates: "estimates", .trends: "trends"]
        static let sizes: [(CGSize, ColorScheme)] = [
            (.init(width: 720, height: 440), .light), (.init(width: 480, height: 400), .dark)
        ]
        static let output = ".build/review095"
        static let preview = ProcessInfo.processInfo.environment["PAPERISLE_VARIANCE_PREVIEW"] == "1"
        static let delay = Duration.milliseconds(350)
        static let unexpected: Testing.Comment = "仅预览复盘不应打开任务"
        static func file(_ name: String, _ scheme: ColorScheme) -> String {
            let suffix = scheme == .dark ? "-compact" : ""
            return "variance-\(name)\(suffix).png"
        }
    }
    private typealias F = Fixture

    private func report() throws -> WeekReflection {
        let monday = try WeekPolicy.decode(F.monday)
        let previous = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
        let next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        let filter = PlanFilter(scope: .week, focus: monday)
        let dates = filter.dates
        try #require(dates.count == PlanPolicy.weekDays)
        let study = try PlanFacet.local(F.learning), work = try PlanFacet.local(F.work)
        var course = PlanItem(title: F.course, project: study, estimatedMinutes: F.estimate)
        try course.setScheduleParts([previous, monday, dates[F.wednesday]].map {
            PlanSchedulePart(day: $0, clock: F.start, minutes: F.part)
        })
        var delivery = PlanItem(title: F.delivery, planned: dates[F.tuesday], project: work, estimatedMinutes: F.estimate)
        var moved = PlanItem(title: F.moved, planned: dates[F.friday], project: study, estimatedMinutes: F.part)
        let period = try ReportPeriod(unit: .week, focus: monday, now: monday)
        let base = try WeekBaseline.capture(items: [course, delivery, moved], preferences: .init(),
                                            catalog: nil, period: period)
        func span(_ day: Date, _ minutes: Int) throws -> PlanWorkSpan {
            let start = try #require(F.start.exactDate(on: day))
            return .init(start: start, end: start.addingTimeInterval(TimeInterval(minutes * PlanWorkPolicy.secondsPerMinute)))
        }
        let final = try span(dates[F.wednesday], F.session)
        let workSpan = try span(dates[F.tuesday], F.session)
        try course.recordWork(.init(kind: .manual, spans: [span(previous, F.part), span(monday, F.session), final]))
        course.status = .done
        course.completed = final.end
        try delivery.recordWork(.init(kind: .manual, spans: [workSpan]))
        delivery.status = .done
        delivery.completed = workSpan.end
        moved.planned = next
        return try WeekReflection(items: [course, delivery, moved], preferences: .init(), filter: filter,
                                  now: next, history: .init(weeks: [base]))
    }

    @Test("本周投入、整项估时和项目趋势在宽屏和窄屏下共用一份跨周记录")
    func tabs() async throws {
        let value = try report()
        let result = value.analysis
        #expect(result.rows.map(\.title) == [F.course, F.delivery, F.moved])
        #expect(result.projects.map(\.name) == [F.learning, F.work])
        #expect(result.seconds == F.thisWeek * PlanWorkPolicy.secondsPerMinute)
        #expect(result.overSeconds == F.part * PlanWorkPolicy.secondsPerMinute)
        #expect(result.underSeconds == (F.estimate - F.session) * PlanWorkPolicy.secondsPerMinute)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for section in Section.allCases {
            let name = try #require(F.names[section])
            let panel = WeekVariancePanel(report: value, warning: nil,
                                          open: { _ in Issue.record(F.unexpected) }, section: section)
            #expect(panel.section == section)
            for (size, scheme) in F.sizes {
                try await capture(panel, size: size, scheme: scheme, defaults: defaults, name: name)
            }
        }
    }

    private func capture(_ panel: WeekVariancePanel, size: CGSize, scheme: ColorScheme,
                         defaults: UserDefaults, name: String) async throws {
        // Match the presentation's finite proposed size. An unconstrained
        // NSHostingView sizes the window to the entire scrollable document.
        let host = NSHostingView(rootView: panel.frame(width: size.width, height: size.height)
            .background(Ink.sheet).foregroundStyle(Ink.primary)
            .environment(\.paperStyle, .plain).environment(\.colorScheme, scheme).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        if F.preview { try await Task.sleep(for: F.delay) } else { await Task.yield() }
        host.layoutSubtreeIfNeeded()
        #expect(!window.isVisible && host.bounds.size == size)
        #expect(host.fittingSize.width <= size.width)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard F.preview else { return }
        let folder = URL(fileURLWithPath: F.output, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: F.file(name, scheme)), options: .atomic)
    }
}
