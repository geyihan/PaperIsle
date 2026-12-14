import Foundation
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("甘特图计划日拖动与边界")
struct GanttDragTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let title = "核对模拟排期"
        static let width: CGFloat = 728, x: CGFloat = 315, y: CGFloat = 92
        static let plot = CGRect(x: x, y: y, width: width, height: GanttUI.row)
        static let zone = "America/Los_Angeles"
        static let transitions = [DateComponents(year: 2026, month: 3, day: 8),
                                  DateComponents(year: 2026, month: 11, day: 1)]
    }
    private typealias S = Sample
    private let monday: Date
    private let period: GanttPeriod

    init() throws {
        monday = try WeekPolicy.decode(S.monday)
        period = try GanttPeriod(focus: monday, zoom: .day, now: monday)
    }

    private func date(_ offset: Int, from start: Date? = nil) throws -> Date {
        try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start ?? monday))
    }

    private func handle(_ page: GanttPeriod, start: Date, deadline: Date?) throws -> GanttDragHandle? {
        let size = S.plot.size
        let block = try #require(GanttBlock(period: page, size: size, planned: start, deadline: deadline))
        return GanttDragHandle(period: page, size: size, block: block, planned: start, deadline: deadline)
    }

    @Test("日和周刻度的屏幕边界反查到同一自然日，月刻度只提供菜单")
    func boundaries() throws {
        for zoom in GanttZoom.allCases {
            let page = try GanttPeriod(focus: monday, zoom: zoom)
            for (index, band) in page.dayBands.enumerated() {
                let start = band.start * S.width, end = band.end * S.width
                for x in [start, (start + end) * GanttUI.mid, end.nextDown] {
                    let target = page.dragTarget(x: x, width: S.width, planned: page.focus, deadline: nil)
                    if zoom == .month {
                        #expect(target == nil)
                    } else {
                        #expect(try target?.day == date(index))
                        #expect(target?.distance == index)
                        #expect(target?.conflict == false)
                    }
                }
            }
        }
    }

    @Test("越出页面、非法坐标与日期上限后多出的空白天不产生改期")
    func invalid() throws {
        for x: CGFloat in [-1, S.width, .nan, .infinity, -.infinity] {
            #expect(period.dragTarget(x: x, width: S.width, planned: monday, deadline: nil) == nil)
        }
        for bad: CGFloat in [.zero, -1, .nan, .infinity] {
            #expect(period.dragTarget(x: .zero, width: bad, planned: monday, deadline: nil) == nil)
        }
        for bad in [Date(timeIntervalSinceReferenceDate: .nan), .distantFuture, .distantPast] {
            #expect(period.dragTarget(x: .zero, width: S.width, planned: bad, deadline: nil) == nil)
            #expect(period.dragTarget(x: .zero, width: S.width, planned: monday, deadline: bad) == nil)
        }
        let last = try GanttPeriod(focus: PlanPolicy.latest, zoom: .week)
        #expect(last.dragTarget(x: S.width.nextDown, width: S.width, planned: last.focus, deadline: nil) == nil)
    }

    @Test("夏令时开始和结束时移动一天均返回相邻自然日的本地零点")
    func daylightSaving() throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: S.zone))
        for components in S.transitions {
            let current = try #require(calendar.date(from: components))
            let next = try #require(calendar.date(byAdding: .day, value: 1, to: current))
            let page = try GanttPeriod(focus: current, zoom: .day, timeZone: calendar.timeZone)
            let x = try #require(page.position(of: next)) * S.width
            let target = try #require(page.dragTarget(x: x, width: S.width, planned: current, deadline: next))
            #expect(target.day == next && target.distance == 1 && !target.conflict)
            let prior = try #require(page.position(of: current)) * S.width
            let reverse = try #require(page.dragTarget(x: prior, width: S.width, planned: next, deadline: nil))
            #expect(reverse.day == current && reverse.distance == -1)
        }
    }

    @Test("单日色块全宽命中，区间仅左端可拖，截断边缘与圆角留白均不可拖")
    func grip() throws {
        for zoom in [GanttZoom.day, .week] {
            let page = try GanttPeriod(focus: monday, zoom: zoom)
            for due in [nil, Optional(monday)] {
                let grip = try #require(try handle(page, start: monday, deadline: due))
                #expect(grip.single && grip.rect == grip.block.rect)
                #expect(grip.contains(CGPoint(x: grip.rect.midX, y: grip.rect.midY)))
                #expect(!grip.contains(grip.rect.origin))
                #expect(!grip.contains(CGPoint(x: grip.rect.midX, y: .zero)))
            }
            let due = try date(5)
            let grip = try #require(try handle(page, start: monday, deadline: due))
            #expect(!grip.single && grip.rect.width < grip.block.rect.width)
            #expect(grip.contains(CGPoint(x: grip.rect.midX, y: grip.rect.midY)))
            #expect(!grip.contains(CGPoint(x: grip.block.rect.midX, y: grip.rect.midY)))
            #expect(grip.rect.maxX <= S.width / CGFloat(page.dayBands.count))
            #expect(try handle(page, start: date(-1), deadline: monday) == nil)
            #expect(try handle(page, start: monday, deadline: page.interval.end) != nil)
        }
        let monthly = try GanttPeriod(focus: monday, zoom: .month)
        #expect(try handle(monthly, start: monday, deadline: nil) == nil)
    }

    @Test("把手留出空间，标题优先排在短条外侧")
    func caption() throws {
        let bar = CGRect(x: .zero, y: .zero, width: 90, height: GanttUI.bar)
        let slot = try #require(GanttCaption(target: bar, width: S.width, textWidth: 72,
                                              allowInside: true, grip: GanttDragUI.grip))
        #expect(slot.position == .after)
    }

    @Test("超出截止日保留红色预览，原计划日、越出行和失效快照均不触发改期")
    func session() throws {
        let due = try date(2)
        let task = PlanItem(title: S.title, planned: monday, due: due)
        let projection = try GanttProjection.make(items: [task], catalog: nil, preferences: .init(),
                                                  filter: .init(focus: monday), interval: period.interval, now: monday)
        let listing = try GanttListing(period: period, projection: projection, selection: .init())
        let index = try #require(listing.lines.firstIndex { if case .task = $0 { return true }; return false })
        func center(_ day: Date) throws -> CGPoint {
            let p = try #require(period.position(of: day))
            return CGPoint(x: S.plot.minX + p * S.width, y: S.plot.midY)
        }
        let start = try center(monday)
        var drag = GanttDragSession(listingID: listing.id, index: index, task: task, plot: S.plot, press: start)
        #expect(drag.matches(listing))
        let next = try GanttListing(period: period, projection: projection, selection: .init())
        #expect(!drag.matches(next))
        let click = CGPoint(x: start.x + GanttDragUI.threshold.nextDown * GanttUI.mid, y: start.y)
        #expect(drag.update(to: click, period: period) == nil)
        #expect(!drag.dragging)
        let same = CGPoint(x: start.x + GanttDragUI.threshold, y: start.y)
        #expect(drag.update(to: same, period: period)?.distance == .zero)
        #expect(drag.dragging)
        let onDue = try center(due)
        #expect(drag.update(to: onDue, period: period)?.conflict == false)
        let late = try center(date(3))
        let proposal = drag.update(to: late, period: period)
        let target = try #require(proposal)
        #expect(target.conflict && target.distance == 3)
        #expect(drag.update(to: CGPoint(x: late.x, y: S.plot.maxY), period: period) == nil)
        #expect(drag.update(to: CGPoint(x: S.plot.minX - 1, y: late.y), period: period) == nil)
    }
}
