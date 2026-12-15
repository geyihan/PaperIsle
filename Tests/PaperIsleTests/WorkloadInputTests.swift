import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("负荷分析输入、日期核对和打开详情")
struct WorkloadInputTests {
    private enum S {
        static let monday = "2026-12-14", task = "送印邀请函", later = "核对邀请人数"
        static let unscheduled = "确认书单", folder = "removed", remote = "meeting"
        static let tick = OmniTodayIndex.afterDeadline
        static let capacity = WorkloadPolicy.defaultCapacity
    }

    private func fixture(_ perform: (PlanStore, URL, Date, Date) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let today = try WeekPolicy.decode(S.monday)
        let next = try #require(PlanPolicy.calendar.dateInterval(of: .day, for: today)).end
        try perform(PlanStore(home: home), home, today, next)
    }

    @Test("七天的计划数和截止数可逐日对账，跨日后保留仍有效的查询")
    func datesAndSearch() throws {
        try fixture { store, _, today, tomorrow in
            try store.save(.init(title: S.task, planned: today, due: tomorrow), replacing: nil)
            try store.save(.init(title: S.later, planned: tomorrow), replacing: nil)
            try store.save(.init(title: S.unscheduled, due: today), replacing: nil)
            let input = try WorkloadInput(store: store, filter: .init(scope: .unscheduled), omniEnabled: false)
            let scope = try input.scope()
            let page = try WorkloadAnalysis(scope: scope, now: today.addingTimeInterval(S.tick), capacity: S.capacity)
            var selection = WorkloadSelection(category: .risk(.overdue), query: S.task)
            for day in page.days {
                selection.toggle(day.date)
                #expect(selection.category == .all && selection.query.isEmpty)
                selection.basis = .planned
                #expect(try selection.results(in: page).count == day.planned)
                selection.basis = .due
                #expect(try selection.results(in: page).count == day.due)
            }
            selection.toggle(today)
            #expect(try selection.results(in: page).map(\.task.item.title) == [S.unscheduled])
            selection.toggle(tomorrow)
            selection.category = .risk(.soon)
            selection.query = S.task
            #expect(try selection.results(in: page).map(\.task.item.title) == [S.task])
            let next = try WorkloadAnalysis(scope: scope, now: tomorrow, capacity: S.capacity)
            selection.reconcile(next)
            #expect(selection.day == tomorrow && selection.query == S.task && selection.category == .risk(.soon))
            selection.toggle(today)
            selection.reconcile(next)
            #expect(selection.day == nil)
            selection.toggle(tomorrow)
            #expect(selection.basis == .planned)
            selection.toggle(tomorrow)
            #expect(selection.day == nil)
        }
    }

    @Test("从当前分析打开原始任务，跨窗口、时钟回拨和超过刷新点均拒绝，操作不写入")
    func currentTask() throws {
        try fixture { store, home, today, _ in
            try store.save(PlanItem(title: S.task, planned: today), replacing: nil)
            let original = try #require(store.items.first)
            let file = home.appending(path: PlanArchivePolicy.file)
            let data = try Data(contentsOf: file)
            let input = try WorkloadInput(store: store, filter: .init(), omniEnabled: false)
            let other = try WorkloadInput(store: store, filter: .init(), omniEnabled: false)
            let page = try WorkloadAnalysis(scope: input.scope(), now: today, capacity: S.capacity)
            let row = try #require(page.rows.first)
            #expect(try input.open(row, from: page, in: store, now: today) == original)
            #expect(throws: Problem.self) { try other.open(row, from: page, in: store, now: today) }
            for time in [page.nextRefresh, today.addingTimeInterval(-S.tick)] {
                #expect(throws: Problem.self) { try input.open(row, from: page, in: store, now: time) }
            }
            #expect(store.generation == input.version)
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test("外部修改阻止旧计划打开和再次创建分析，重新载入后旧凭据仍无效")
    func staleArchive() throws {
        try fixture { store, home, today, _ in
            try store.save(PlanItem(title: S.task), replacing: nil)
            let input = try WorkloadInput(store: store, filter: .init(), omniEnabled: false)
            let page = try WorkloadAnalysis(scope: input.scope(), now: today, capacity: S.capacity)
            let row = try #require(page.rows.first)
            let other = PlanStore(home: home)
            try other.save(PlanItem(title: S.later), replacing: nil)
            #expect(throws: Problem.self) { try input.open(row, from: page, in: store, now: today) }
            #expect(throws: Problem.self) { try WorkloadInput(store: store, filter: .init(), omniEnabled: false) }
            store.reload()
            #expect(throws: Problem.self) { try input.open(row, from: page, in: store, now: today) }
            let refreshed = try WorkloadInput(store: store, filter: .init(), omniEnabled: false)
            #expect(try refreshed.scope().rows.count == store.items.count)
            let orphan = PlanFilter(customer: .init(folderID: S.folder))
            #expect(throws: Problem.self) { try WorkloadInput(store: store, filter: orphan, omniEnabled: true) }
        }
    }

    @Test("按知识库筛选外部任务时核验独立关联存档，纯本机来源和全库不依赖关联")
    func links() throws {
        try fixture { store, home, today, _ in
            let plan = OmniPlanRecord(id: S.remote, title: S.task, project: nil, tags: [], planned: today,
                                      due: nil, completed: nil, status: .open)
            let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.remote], parents: [:])
            try store.mergeSnapshot(.init(items: [plan], catalog: catalog), links: [], at: today)
            try store.configure(PlanPreferences(group: .library))
            let filter = PlanFilter(selected: [PlanProjection.unassigned])
            let input = try WorkloadInput(store: store, filter: filter, omniEnabled: true)
            #expect(input.watchesLinks)
            let page = try WorkloadAnalysis(scope: input.scope(), now: today, capacity: S.capacity)
            let row = try #require(page.rows.first)
            let key = EntryKey(library: UUID(), document: UUID())
            try TaskLinkStore(home: home).reserve(id: UUID(), key: key, anchor: nil, title: S.task)
            #expect(throws: Problem.self) { try input.open(row, from: page, in: store, now: today) }
            #expect(throws: Problem.self) { try WorkloadInput(store: store, filter: filter, omniEnabled: true) }
            let local = PlanFilter(source: .local, selected: filter.selected)
            #expect(try !WorkloadInput(store: store, filter: local, omniEnabled: true).watchesLinks)
            #expect(try !WorkloadInput(store: store, filter: .init(), omniEnabled: true).watchesLinks)
        }
    }
}
