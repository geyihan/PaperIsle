import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
struct TaskBoardToolbarTests {
    private enum Fixture {
        static let monday = "2020-12-28"
        static let sizes = [PlannerLayout.min, PlannerLayout.base, PlannerLayout.max]
        static let customTitle = "学习中", all = "全部"
        static let longTitle = String(repeating: "学", count: TaskBoardPolicy.maxName)
        static let titles = [TaskBoardLane.doing.name, longTitle, TaskBoardPeriod.Subset.overdue.rawValue]
    }

    @Test("看板快捷筛选恢复隐藏的已完成列，切换周期保留焦点并退出未排期")
    func selection() throws {
        let focus = try WeekPolicy.decode(Fixture.monday)
        var period = TaskBoardPeriod(focus: focus)
        var visible = false
        let toolbar = TaskBoardToolbar(
            period: Binding(get: { period }, set: { period = $0 }),
            summary: nil, showDone: Binding(get: { visible }, set: { visible = $0 })
        )
        toolbar.select(.done)
        #expect(visible && period.subset == .done)
        toolbar.navigate(unit: .week, focus: focus)
        #expect(period == TaskBoardPeriod(unit: .week, focus: focus, subset: .done))
        toolbar.select(.done)
        #expect(visible && period.subset == .period)
        toolbar.select(.doing)
        #expect(period.subset == .doing)
        toolbar.select(.overdue)
        #expect(period.subset == .overdue)
        toolbar.select(.unscheduled)
        #expect(period.subset == .unscheduled)
        toolbar.navigate(unit: .month, focus: focus)
        let expected = TaskBoardPeriod(unit: .month, focus: focus)
        #expect(period == expected)
        toolbar.navigate(unit: .day, focus: .distantPast)
        #expect(period == expected)
    }

    @Test("进行中快捷筛选跟随自定义列名，列名与入口重名时保留两者的区别")
    func customColumn() throws {
        var state = TaskBoardState()
        let doing = try #require(state.columns.firstIndex { $0.id == .doing })
        let queue = try #require(state.columns.firstIndex { $0.id == .queue })
        state.columns[doing].title = Fixture.customTitle
        state.columns[queue].title = TaskBoardLane.doing.name
        try state.validate()
        var period = TaskBoardPeriod()
        var toolbar = TaskBoardToolbar(period: Binding(get: { period }, set: { period = $0 }),
                                       summary: .init(), showDone: .constant(true), doingTitle: state.columns[doing].title)
        #expect(toolbar.title(for: .doing) == Fixture.customTitle)
        #expect(toolbar.hint(for: .doing).contains(Fixture.customTitle))
        toolbar.select(.doing)
        #expect(period.subset == .doing)
        for subset in [TaskBoardPeriod.Subset.period, .overdue, .unscheduled] {
            let name = subset == .period ? Fixture.all : subset.rawValue
            state.columns[doing].title = name
            try state.validate()
            toolbar.doingTitle = name
            #expect(toolbar.title(for: subset) == name)
            #expect(toolbar.title(for: .doing) != name && toolbar.title(for: .doing).contains(name))
            #expect(toolbar.hint(for: .doing).contains(name))
        }
    }

    @Test("跨年周工具栏含长列名在最小、默认和最大窗口内保持单行", arguments: Fixture.titles)
    func crossYearWidth(_ title: String) throws {
        _ = NSApplication.shared
        let period = TaskBoardPeriod(unit: .week, focus: try WeekPolicy.decode(Fixture.monday))
        let toolbar = TaskBoardToolbar(period: .constant(period), summary: .init(), showDone: .constant(true),
                                       doingTitle: title)
        #expect(toolbar.hint(for: .doing).contains(title))
        for size in Fixture.sizes {
            let width = size.width - MistLayout.interval - MistLayout.interval
            // Measure the controls themselves, before the overflow scroll view.
            let host = NSHostingView(rootView: toolbar.row(width: width).fixedSize())
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width > .zero && host.fittingSize.width <= width)
            #expect(host.fittingSize.height == PlannerLayout.stripHeight)
        }
    }
}
