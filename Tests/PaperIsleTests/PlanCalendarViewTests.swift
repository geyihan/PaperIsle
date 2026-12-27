import SwiftUI
import Testing
@testable import PaperIsle

@Suite("计划中心日历展示")
struct PlanCalendarViewTests {
    private typealias Layout = PlanCalendarLayout
    private enum Fixture {
        static let original = DateComponents(year: 2026, month: 12, day: 31, hour: 23, minute: 59)
        static let next = DateComponents(year: 2027, month: 1, day: 1, hour: 0, minute: 1)
        static let task = "测试任务"
        static let remote = "of-test"
        static let child = "of-child"
        static let leaf = "of-leaf"
        static let revision: Int64 = 1_800_000_000_000
        static func state(repeating: Bool = false, past: Bool = false) -> OmniCatalog.CompletionState {
            .init(repeating: repeating, past: past, modified: revision)
        }
        static func nestedCatalog(root: OmniCatalog.CompletionState) -> OmniCatalog {
            .init(folders: [], projects: [], taskIDs: [leaf, child, remote],
                  parents: [child: remote, leaf: child], tags: [], plannedDates: [:], displayOnly: [],
                  completionStates: [remote: root, child: state(), leaf: state()])
        }
        static let tag = PlanFacet(id: "sample", path: ["父标签", "二级标签"])
        static let other = PlanFacet(id: "other", path: ["第二个标签"])
        static let project = PlanFacet(id: "project", path: ["文件夹", "项目"])
        static let library = "本地演示库"
    }

    @Test("完成与进行中的标记有独立的颜色和图形")
    func completionMark() {
        let today = Date.now
        var item = PlanItem(title: Fixture.task, status: .doing, planned: today)
        let running = PlanCalendarMark(item: item, today: today)
        item.status = .done
        item.completed = today
        let done = PlanCalendarMark(item: item, today: today)
        #expect(done.symbolTone == Ink.completion)
        #expect(running.symbolTone == Layout.running)
        #expect(done.glyph != running.glyph)
    }

    @Test("普通清单和周列高亮消失或转移时保留方向键位置，禁止操作旧行")
    func expiredKeyboardSelection() throws {
        let first = PlanItem(title: Fixture.task)
        let last = PlanItem(title: Fixture.library)
        let rows = [first, last]
        let active = PlanKeyboardSelection(rows: rows, focusedID: last.id, highlightedID: last.id, timeline: false)
        #expect(active.target == last)
        let index = try #require(active.index)
        for highlight in [nil, first.id] {
            let stale = PlanKeyboardSelection(rows: rows, focusedID: last.id, highlightedID: highlight, timeline: false)
            #expect(stale.index == index && stale.target == nil)
        }
        let hidden = PlanKeyboardSelection(rows: [first], focusedID: last.id, highlightedID: last.id, timeline: false)
        #expect(hidden.index == nil && hidden.target == nil)
        let unselected = PlanKeyboardSelection(rows: rows, focusedID: nil, highlightedID: last.id, timeline: false)
        #expect(unselected.index == nil && unselected.target == nil)
    }

    @Test("时间网格独立使用可见焦点，不受清单高亮计时影响")
    func timelineKeyboardSelection() {
        let item = PlanItem(title: Fixture.task)
        let visible = PlanKeyboardSelection(rows: [item], focusedID: item.id, highlightedID: nil, timeline: true)
        #expect(visible.target == item)
        let hidden = PlanKeyboardSelection(rows: [], focusedID: item.id, highlightedID: item.id, timeline: true)
        #expect(hidden.target == nil)
    }

    @Test("空格与勾选共用完成操作，禁止恢复已取消或已失联的任务", arguments: [PlanOrigin.local, .markdown])
    func keyboardCompletion(_ origin: PlanOrigin) {
        var item = PlanItem(title: Fixture.task, origin: origin)
        for status in PlanStatus.allCases {
            item.status = status
            item.missing = false
            let mark = PlanCalendarMark(item: item, today: .now)
            switch status {
            case .todo, .doing: #expect(mark.toggleTarget == .done)
            case .done: #expect(mark.toggleTarget == .todo)
            case .cancelled: #expect(mark.toggleTarget == nil)
            }
            item.missing = true
            #expect(PlanCalendarMark(item: item, today: .now).toggleTarget == nil)
        }
    }

    @Test("跨年改期即便只过两分钟仍按日历日计算，提前完成不记为晚完成")
    func dayBoundary() throws {
        let original = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let next = try #require(PlanPolicy.calendar.date(from: Fixture.next))
        var item = PlanItem(title: Fixture.task, status: .done, planned: next, original: original, completed: next)
        let mark = PlanCalendarMark(item: item, today: next)
        #expect(mark.lateDays == 1)
        #expect(mark.warning == "晚 1 天")
        #expect(mark.movement(review: false)?.contains(original.formatted(Desktop.dateFormat)) == true)
        #expect(mark.movement(review: true)?.contains(next.formatted(Desktop.dateFormat)) == true)
        item.planned = nil
        #expect(PlanCalendarMark(item: item, today: next).movement(review: true) == "移回未排期")
        item.planned = next
        item.original = next
        item.completed = original
        let early = PlanCalendarMark(item: item, today: next)
        #expect(early.lateDays == .zero)
        #expect(early.movement(review: false) == nil)
        #expect(early.warning == nil)
    }

    @Test("本地和 Markdown 全天截止包含当天，OmniFocus 零点仍是精确时刻",
          arguments: PlanOrigin.allCases)
    func deadlineWarnings(_ origin: PlanOrigin) throws {
        let calendar = PlanPolicy.calendar
        let evening = try #require(calendar.date(from: Fixture.original))
        let day = calendar.startOfDay(for: evening)
        let next = try #require(calendar.date(from: Fixture.next))
        let midnight = calendar.startOfDay(for: next)
        var item = PlanItem(title: Fixture.task, origin: origin, due: day)
        let exact = origin == .omniFocus
        #expect(PlanDeadline.isDateOnly(item) == !exact)
        #expect(PlanCalendarMark(item: item, today: day).warning == nil)
        #expect(PlanCalendarMark(item: item, today: evening).warning == (exact ? "已逾期" : nil))
        #expect(PlanCalendarMark(item: item, today: midnight).warning == "已逾期")
        item.status = .done
        item.completed = evening
        #expect(PlanCalendarMark(item: item, today: next).warning == (exact ? "逾期完成" : nil))
        item.completed = midnight
        #expect(PlanCalendarMark(item: item, today: next).warning == "逾期完成")
        item.due = evening
        #expect(!PlanDeadline.isDateOnly(item))
        #expect(!PlanDeadline.hasPassed(item, at: evening))
        #expect(PlanDeadline.hasPassed(item, at: midnight))
    }

    @Test("周任务超期按当前计划的本地自然日计算，独立保留截止时刻判断",
          arguments: [PlanStatus.todo, .doing])
    func plannedDays(_ status: PlanStatus) throws {
        let calendar = PlanPolicy.calendar
        let original = try #require(calendar.date(from: Fixture.original))
        let next = try #require(calendar.date(from: Fixture.next))
        var item = PlanItem(title: Fixture.task, status: status, planned: original, original: original)
        let overdue = PlanCalendarMark(item: item, today: next)
        #expect(overdue.plannedOverdueDays(isContext: false) == 1)
        #expect(overdue.plannedOverdueDays(isContext: true) == nil)
        #expect(overdue.warning == nil)

        item.due = original
        let both = PlanCalendarMark(item: item, today: next)
        #expect(both.plannedOverdueDays(isContext: false) == 1 && both.warning == "已逾期")
        item.planned = next
        let moved = PlanCalendarMark(item: item, today: next)
        #expect(moved.plannedOverdueDays(isContext: false) == nil && moved.warning == "已逾期")
        #expect(PlanCalendarMark(item: item, today: original).plannedOverdueDays(isContext: false) == nil)
    }

    @Test("周任务超期排除取消、已完成、失联、无独立排期和无效时间")
    func excludedPlans() throws {
        let original = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let next = try #require(PlanPolicy.calendar.date(from: Fixture.next))
        var item = PlanItem(title: Fixture.task, origin: .omniFocus, planned: original,
                            original: original, remoteID: Fixture.remote)
        let active = PlanCalendarMark(item: item, today: next)
        #expect(active.plannedOverdueDays(isContext: false) == 1 && !active.canToggle)
        for status in [PlanStatus.cancelled, .done] {
            item.status = status
            #expect(PlanCalendarMark(item: item, today: next).plannedOverdueDays(isContext: false) == nil)
        }
        item.status = .todo
        item.missing = true
        #expect(PlanCalendarMark(item: item, today: next).plannedOverdueDays(isContext: false) == nil)
        item.missing = false
        item.planned = nil
        #expect(PlanCalendarMark(item: item, today: next).plannedOverdueDays(isContext: false) == nil)
        item.planned = Date(timeIntervalSinceReferenceDate: -.infinity)
        #expect(PlanCalendarMark(item: item, today: next).plannedOverdueDays(isContext: false) == nil)
    }

    @Test("插件关闭时保留外部任务的状态和详情，禁用勾选")
    func remoteStatuses() throws {
        let before = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let after = try #require(PlanPolicy.calendar.date(from: Fixture.next))
        var item = PlanItem(title: Fixture.task, origin: .omniFocus, status: .todo, planned: before,
                            original: before, due: after, remoteID: Fixture.remote)
        #expect(PlanCalendarMark(item: item, today: before).warning == nil)
        item.due = before
        let open = PlanCalendarMark(item: item, today: after)
        #expect(!open.canToggle)
        #expect(open.statusHelp.contains(Layout.details))
        #expect(open.canReveal)
        #expect(open.warning == "已逾期")
        item.status = .done
        let unknown = PlanCalendarMark(item: item, today: after)
        #expect(unknown.lateDays == nil)
        #expect(unknown.warning == "完成时间未知")
        item.missing = true
        item.completed = after
        let missing = PlanCalendarMark(item: item, today: after)
        #expect(!missing.canReveal)
        #expect(missing.lateDays == nil)
        #expect(missing.warning == "来源未找到")
    }

    @Test("日历和项目共用勾选状态，提示完成与重开都会同步至 OmniFocus")
    func remoteCompletion() {
        let today = Date.now
        var item = PlanItem(title: Fixture.task, origin: .omniFocus, remoteID: Fixture.remote)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.remote], parents: [:],
                                  tags: [], plannedDates: [:], displayOnly: [])
        let ready = OmniCompletionAccess(enabled: true, catalog: catalog)
        let open = PlanCalendarMark(item: item, today: today, completion: ready)
        #expect(open.canToggle)
        #expect(open.toggleTarget == .done)
        #expect(!open.isPending)
        #expect(open.statusHelp.contains(PlanOrigin.omniFocus.label))

        let busy = OmniCompletionAccess(enabled: true, catalog: catalog, pending: item.id)
        let pending = PlanCalendarMark(item: item, today: today, completion: busy)
        #expect(pending.isPending)
        #expect(!pending.canToggle)
        #expect(pending.toggleTarget == nil)
        #expect(pending.statusHelp != open.statusHelp)
        let local = PlanCalendarMark(item: PlanItem(title: Fixture.task), today: today, completion: busy)
        #expect(!local.isPending && local.canToggle)

        item.status = .done
        item.completed = today
        let done = PlanCalendarMark(item: item, today: today, completion: ready)
        #expect(done.canToggle)
        #expect(done.toggleTarget == .todo)
        #expect(done.toggleLabel != open.toggleLabel)
        #expect(done.statusHelp.contains(PlanOrigin.omniFocus.label))
        let stale = OmniCompletionAccess(enabled: true, catalog: catalog, requiresRefresh: true)
        let locked = PlanCalendarMark(item: item, today: today, completion: stale)
        #expect(!locked.canToggle)
        #expect(locked.toggleTarget == nil)
        #expect(locked.statusHelp.contains(Layout.details))
    }

    @Test("筛选隐藏子任务时，旧目录提示刷新，新目录仍说明父任务的操作范围")
    func filteredInboxParent() throws {
        let today = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let parent = PlanItem(title: Fixture.task, origin: .omniFocus, planned: today, remoteID: Fixture.remote)
        let child = PlanItem(title: Fixture.task, origin: .omniFocus, remoteID: Fixture.child)
        var catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.remote, Fixture.child],
                                  parents: [Fixture.child: Fixture.remote], tags: [], plannedDates: [:], displayOnly: [])
        let index = try OmniProjectIndex(catalog: catalog, items: [parent, child])
        let page = try index.page(selection: .inbox, scope: .today, collapsed: [], now: today)
        let row = try #require(page.rows.first)
        #expect(row.id == parent.id && !row.hasChildren)
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        let legacy = PlanCalendarMark(item: row.item, today: today, completion: access)
        #expect(!legacy.canToggle && legacy.toggleLabel == OmniWritePolicy.refresh.message)
        #expect(PlanCalendarMark(item: child, today: today, completion: access).canToggle)
        catalog.completionStates = [Fixture.remote: Fixture.state(), Fixture.child: Fixture.state()]
        let updated = OmniCompletionAccess(enabled: true, catalog: catalog, items: [parent, child])
        let current = PlanCalendarMark(item: row.item, today: today, completion: updated)
        #expect(current.canToggle && current.marker == .group)
        #expect(current.statusHelp.contains("子任务"))
    }

    @Test("普通父任务可以重开，关闭时所有下级都不能单独重开")
    func groupReopening() {
        let catalog = Fixture.nestedCatalog(root: Fixture.state())
        var parent = PlanItem(title: Fixture.task, origin: .omniFocus, status: .done, remoteID: Fixture.remote)
        let child = PlanItem(title: Fixture.task, origin: .omniFocus, status: .done, remoteID: Fixture.child)
        let leaf = PlanItem(title: Fixture.task, origin: .omniFocus, status: .done, remoteID: Fixture.leaf)
        let closed = OmniCompletionAccess(enabled: true, catalog: catalog, items: [parent, child, leaf])
        #expect(closed.allows(parent) && closed.hint(parent).contains("重开"))
        #expect(!closed.allows(child) && !closed.allows(leaf))
        parent.status = .todo
        let reopened = OmniCompletionAccess(enabled: true, catalog: catalog, items: [parent, child, leaf])
        #expect(reopened.allows(child) && !reopened.allows(leaf))
    }

    @Test("重复父任务与普通下级允许直接完成，历史实例整棵子树只读")
    func repeatingFamily() {
        let root = PlanItem(title: Fixture.task, origin: .omniFocus, remoteID: Fixture.remote)
        let leaf = PlanItem(title: Fixture.task, origin: .omniFocus, remoteID: Fixture.leaf)
        let catalog = Fixture.nestedCatalog(root: Fixture.state(repeating: true))
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        let mark = PlanCalendarMark(item: root, today: .now, completion: access)
        #expect(mark.canToggle && mark.marker == .repeatingGroup)
        #expect(mark.statusHelp.contains("本次") && mark.toggleLabel.contains("子任务"))
        #expect(access.allows(leaf) && access.marker(leaf) == nil)
        let history = Fixture.nestedCatalog(root: Fixture.state(past: true))
        let previous = OmniCompletionAccess(enabled: true, catalog: history)
        for item in [root, leaf] {
            let entry = PlanCalendarMark(item: item, today: .now, completion: previous)
            #expect(!entry.canToggle && entry.marker == .past)
            #expect(entry.statusHelp.contains(Layout.details) && entry.statusHelp.contains("历史"))
        }
    }

    @Test("重复单项只完成本次，已完成的重复任务不能直接重开")
    func singleOccurrence() {
        var item = PlanItem(title: Fixture.task, origin: .omniFocus, remoteID: Fixture.remote)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.remote], parents: [:],
                                  tags: [], plannedDates: [:], displayOnly: [],
                                  completionStates: [Fixture.remote: Fixture.state(repeating: true)])
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        #expect(access.allows(item) && access.marker(item) == .repeating)
        #expect(access.hint(item).contains("本次"))
        item.status = .done
        #expect(!access.allows(item))
    }

    @Test("多标签任务保留真实层级和数量，同时支持切换项目和知识库")
    func grouping() {
        let item = PlanItem(title: Fixture.task, key: .init(library: UUID(), document: UUID()),
                            libraryName: Fixture.library, project: Fixture.project, tags: [Fixture.tag, Fixture.other])
        let mark = PlanCalendarMark(item: item, today: .now)
        #expect(mark.category(.tag) == "二级标签 +1")
        #expect(mark.path(.tag) == "父标签 › 二级标签、第二个标签")
        #expect(mark.path(.project) == "文件夹 › 项目")
        #expect(mark.category(.project) == "文件夹 › 项目")
        #expect(mark.category(.library) == Fixture.library)
        #expect(mark.canToggle && mark.canReveal)
    }

    @Test("无计划不显示进度，极端计数不得溢出绘制区域")
    func boundedProgress() {
        #expect(Layout.progress(finished: 1, total: 0) == 0)
        #expect(Layout.progress(finished: -1, total: 2) == 0)
        #expect(Layout.progress(finished: 1, total: 2) == 0.5)
        #expect(Layout.progress(finished: Int.max, total: 1) == 1)
    }

    @Test("月份按周一开头分组，月份前后补齐整周，空输入安全返回")
    func monthAlignment() throws {
        let anchor = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let dates = PlanFilter(scope: .month, focus: anchor).dates
        let days = dates.map { PlanDay(date: $0, items: []) }
        let rows = Layout.monthRows(days)
        #expect(Layout.monthRows([]).isEmpty)
        #expect(!rows.isEmpty)
        for row in rows {
            #expect(row.count == PlanPolicy.weekDays)
            let first = try #require(row.first)
            let last = try #require(row.last)
            #expect(Layout.weekday(first.date) == "周一")
            #expect(Layout.weekday(last.date) == "周日")
        }
        #expect(rows.flatMap { $0.map(\.date) } == dates)
    }

    @MainActor
    @Test("日、周、月及复盘在最窄和最宽窗口保留固定边界，长标签不会撑开日历")
    func windowBounds() throws {
        let anchor = try #require(PlanPolicy.calendar.date(from: Fixture.original))
        let long = String(repeating: "长", count: PlanPolicy.maxTitle)
        let tag = PlanFacet(id: Fixture.tag.id, path: [String(long.prefix(PlanPolicy.maxFacet))])
        let item = PlanItem(title: long, planned: anchor, original: anchor, tags: [tag])
        let sizes = [CGSize(width: 830, height: 290), CGSize(width: 1500, height: 600)]
        for scope in PlanScope.allCases {
            let dates = PlanFilter(scope: scope, focus: anchor).dates
            let days = dates.map { PlanDay(date: $0, items: [item]) }
            let view = PlanCalendarView(scope: scope, days: days, focus: anchor, today: anchor, group: .tag,
                                        selectDay: { _ in }, add: { _ in }, edit: { _ in },
                                        toggle: { _ in }, reveal: { _ in })
            for size in sizes {
                let renderer = ImageRenderer(content: view)
                renderer.proposedSize = ProposedViewSize(size)
                var bounds: CGSize?
                renderer.render { value, _ in bounds = value }
                #expect(bounds == size)
            }
        }
    }
}
