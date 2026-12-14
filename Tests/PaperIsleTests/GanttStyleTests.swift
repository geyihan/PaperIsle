import Foundation
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("甘特图时间块、标题和配色")
struct GanttStyleTests {
    private enum Sample {
        static let start = "2026-12-14"
        static let width: CGFloat = 700
        static let size = CGSize(width: width, height: GanttUI.row)
        static let narrow: CGFloat = 25
        static let word: CGFloat = 60
    }

    private enum Contrast {
        static let minimum = 4.5, offset = 0.05
        // Relative luminance for linear sRGB as defined by WCAG.
        static let red = 0.2126, green = 0.7152, blue = 0.0722

        static func luminance(_ rgb: Color.Resolved) -> Double {
            red * Double(rgb.linearRed) + green * Double(rgb.linearGreen) + blue * Double(rgb.linearBlue)
        }

        static func ratio(_ first: Double, _ second: Double) -> Double {
            (max(first, second) + offset) / (min(first, second) + offset)
        }
    }

    private typealias S = Sample
    private let period: GanttPeriod
    private let start: Date

    init() throws {
        start = try WeekPolicy.decode(S.start)
        period = try GanttPeriod(focus: start, zoom: .day, now: start)
    }

    @Test("任务条保留完整日宽，只有计划的任务仅标记所在日，只有截止的任务保留菱形")
    func scheduledDay() throws {
        let width = S.width / CGFloat(period.dayBands.count)
        let only = try #require(GanttBlock(period: period, size: S.size, planned: start, deadline: nil))
        #expect(only.rect.minX == GanttUI.blockInset)
        #expect(only.rect.maxX == width - GanttUI.blockInset)
        let late = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: 8, to: start))
        let sameDay = try #require(GanttBlock(period: period, size: S.size, planned: late, deadline: start))
        #expect(sameDay.rect == only.rect)
        #expect(GanttBlock(period: period, size: S.size, planned: nil, deadline: late) == nil)
        #expect(GanttBlock(period: period, size: S.size, planned: nil, deadline: nil) == nil)
        let due = GanttPlot(period: period, size: S.size, planned: nil, deadline: start, completed: start)
        #expect(due.due != nil && due.window == nil)
        let done = try #require(due.done)
        #expect(done.y > only.rect.midY && done.y + GanttUI.markerPad <= S.size.height)
    }

    @Test("跨期只裁切未显示的端点，冲突和非法尺寸不绘制")
    func clipping() throws {
        let prior = start.addingTimeInterval(-1), next = period.interval.end
        let left = try #require(GanttBlock(period: period, size: S.size, planned: prior, deadline: start))
        #expect(left.clippedStart && !left.clippedEnd && left.rect.minX == .zero)
        let right = try #require(GanttBlock(period: period, size: S.size, planned: start, deadline: next))
        #expect(!right.clippedStart && right.clippedEnd && right.rect.maxX == S.width)
        let all = try #require(GanttBlock(period: period, size: S.size, planned: prior, deadline: next, summary: true))
        #expect(all.rect.width == S.width && all.rect.height == GanttUI.projectBar)
        #expect(GanttBlock(period: period, size: S.size, planned: start, deadline: prior) == nil)
        #expect(GanttBlock(period: period, size: S.size, planned: next, deadline: next) == nil)
        for bad in [CGFloat.zero, -.infinity, .nan, .infinity] {
            let size = CGSize(width: bad, height: GanttUI.row)
            #expect(GanttBlock(period: period, size: size, planned: start, deadline: start) == nil)
        }
    }

    @Test("长条标题居中，短条贴边时换侧，超长标题和无效宽度不溢出")
    func titles() throws {
        func caption(_ x: CGFloat, _ width: CGFloat, length: CGFloat = S.word) -> GanttCaption? {
            let target = CGRect(x: x, y: .zero, width: width, height: GanttUI.bar)
            return GanttCaption(target: target, width: S.width, textWidth: length, allowInside: true)
        }
        #expect(caption(.zero, S.width)?.position == .inside)
        #expect(caption(.zero, S.narrow)?.position == .after)
        #expect(caption(S.width - S.narrow, S.narrow)?.position == .before)
        let long = try #require(caption(.zero, S.width / 2, length: S.width))
        #expect(long.position == .inside && long.available < S.width / 2)
        #expect(caption(S.width, S.narrow) == nil)
        #expect(caption(.zero, S.narrow, length: .nan) == nil)
        #expect(caption(.zero, .zero) == nil)
    }

    @Test("统一色和按项目配色均不受任务状态、项目重命名和折叠影响")
    func colors() throws {
        let facet = try PlanFacet.local("春季书展")
        let first = PlanItem(title: "准备展品", planned: start, project: facet)
        let second = PlanItem(title: "布展", status: .done, planned: start, completed: start, project: facet)
        let source = try GanttProjection.make(items: [first, second], catalog: nil, preferences: .init(),
                                              filter: .init(focus: start), interval: period.interval, now: start)
        let project = try #require(source.projects.first)
        let expected = GanttPalette.block(for: .project(project, folded: true), colorByProject: true)
        let listing = try GanttListing(period: period, projection: source, selection: .init())
        #expect(listing.lines.count == 3)
        for line in listing.lines {
            #expect(GanttPalette.block(for: line, colorByProject: false) == GanttPalette.primary)
            #expect(GanttPalette.block(for: line, colorByProject: true) == expected)
        }
        var renamed = first
        renamed.project = PlanFacet(id: facet.id, path: ["秋季书展"])
        #expect(GanttPalette.projectColor(GanttProjection.projectKey(for: renamed)) == expected)
    }

    @Test("所有界面风格下时间块文字对比度至少为 4.5")
    func contrast() {
        for style in PaperStyle.allCases {
            for mode in [ColorScheme.light, .dark] {
                let foreground = Contrast.luminance(Ink.resolve(GanttPalette.onBlock, style: style, scheme: mode))
                for fill in GanttPalette.projects {
                    let background = Contrast.luminance(Ink.resolve(fill, style: style, scheme: mode))
                    #expect(Contrast.ratio(foreground, background) >= Contrast.minimum)
                }
            }
        }
    }
}
