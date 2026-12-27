import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct CustomerBriefingTests {
    private struct Sample {
        static let now = ActionFixture.now
        static let today = PlanPolicy.calendar.startOfDay(for: now)
        static let tick = OmniTodayIndex.afterDeadline
        static let start = "2026-12-28", nextWeek = "2027-01-04"
        static let customer = OmniCatalog.Folder(id: "customer", name: "示例客户", parentID: nil)
        static let nested = OmniCatalog.Folder(id: "nested", name: "试点", parentID: customer.id)
        static let outside = OmniCatalog.Folder(id: "outside", name: customer.name, parentID: nil)
        static let project = PlanFacet(id: "pilot", path: [customer.name, nested.name, "验收"])
        static let direct = PlanFacet(id: "direct", path: [customer.name, project.name])
        static let other = PlanFacet(id: "other", path: direct.path)
        static let wait = ActionFixture.wait
        static let note = "合成备注，不应进入议题"
        static let oldPath = "原目录"
        static let parent = "parent", child = "child", prefix = "item_"
        static let grandchild = "grandchild", local = "local", removed = "removed"
        static let past = "past", occurrence = "cycle.1", delivered = "cycle.2"
        static let morning = PlanClock(hour: 9, minute: .zero), noon = PlanClock(hour: 12, minute: .zero)
        static let afternoon = PlanClock(hour: 16, minute: .zero), gap = PlanClock(hour: 2, minute: 30)
        static let spring = DateComponents(year: 2026, month: 3, day: 8)
        static let zone = "America/Los_Angeles"
        static let unavailableTag = "无法确认原 OmniFocus 等待标签"

        let scope: BriefingScope
        let snapshot: ActionSnapshot
        let catalog: OmniCatalog

        static func task(_ key: String, project: PlanFacet = Sample.project, status: PlanStatus = .todo,
                         completed: Date? = nil, due: Date? = nil, tags: [PlanFacet] = []) -> PlanItem {
            PlanItem(title: key, origin: .omniFocus, status: status, completed: completed,
                     due: due, project: project, tags: tags, remoteID: key, note: note)
        }

        init(_ items: [PlanItem], parents: [String: String] = [:], projectID: String? = nil,
             projectStatus: OmniCatalog.ProjectStatus = .active, historical: Set<String> = [],
             sources: CustomerSources = .omni, tagID: String? = nil, work: PlanWorkScope = .init(),
             rules: ActionRules = ActionRules(waitingTag: Sample.wait.id), now: Date = Sample.now,
             configure: (inout OmniCatalog) -> Void = { _ in }) throws {
            let projects = [
                OmniCatalog.Project(id: Self.project.id, name: Self.project.name, folderID: Self.nested.id, status: projectStatus),
                OmniCatalog.Project(id: Self.direct.id, name: Self.direct.name, folderID: Self.customer.id, status: .active),
                OmniCatalog.Project(id: Self.other.id, name: Self.other.name, folderID: Self.outside.id, status: .active)
            ]
            let live = items.filter { !$0.missing }.compactMap(\.remoteID)
            guard Set(live).count == live.count else { throw PlanArchivePolicy.invalidSync }
            var catalog = OmniCatalog(
                folders: [Self.customer, Self.nested, Self.outside], projects: projects, taskIDs: live,
                parents: parents, tags: [Self.wait], plannedDates: [:], displayOnly: [],
                completionStates: Dictionary(uniqueKeysWithValues: live.map {
                    ($0, .init(repeating: false, past: historical.contains($0), modified: nil))
                }),
                taskMeta: Dictionary(uniqueKeysWithValues: live.map { ($0, .init()) }),
                tagMeta: [Self.wait.id: .init(status: .onHold, allowsNextAction: false)]
            )
            configure(&catalog)
            self.catalog = catalog
            var preferences = PlanPreferences()
            preferences.workScope = work
            let selection = OmniCustomerScope(folderID: Self.customer.id, projectID: projectID, tagID: tagID, sources: sources)
            scope = try BriefingScope(customer: selection, catalog: catalog, items: items, preferences: preferences, now: now)
            snapshot = try ActionSnapshot(items: items, catalog: catalog, preferences: preferences, rules: rules,
                                          now: now, briefing: scope)
        }

        func briefing(since: Date = Sample.today) throws -> CustomerBriefing {
            try CustomerBriefing(scope: scope, snapshot: snapshot, since: since)
        }
    }

    private typealias F = Sample

    private func section(_ kind: CustomerBriefing.Kind, in page: CustomerBriefing) throws -> CustomerBriefing.Section {
        try #require(page.sections.first { $0.kind == kind })
    }

    @Test("成果以本地起始日零点至当前时刻为闭区间，只算实际完成的末级任务")
    func completionBoundaries() throws {
        let start = try WeekPolicy.decode(F.start), next = try WeekPolicy.decode(F.nextWeek)
        let now = next.addingTimeInterval(-F.tick)
        let parent = F.task(F.parent, status: .done, completed: now)
        let first = F.task(F.child, status: .done, completed: start)
        var last = F.task("last", status: .done, completed: now)
        last.extra = true
        var missing = F.task("missing", status: .done, completed: now)
        missing.missing = true
        var previous = F.task("previous", status: .done, completed: start.addingTimeInterval(-F.tick))
        previous.planned = start
        let rows = [parent, first, previous, last, missing, F.task("future", status: .done, completed: next),
                    F.task("unknown", status: .done), F.task("cancelled", status: .cancelled, due: start)]
        let input = try F(rows, parents: [F.child: F.parent], now: now)
        let page = try input.briefing(since: start.addingTimeInterval(F.tick))
        #expect(page.since == start && page.now == now && !page.isEmpty)
        let results = try section(.completed, in: page)
        #expect(results.rows.map(\.id) == [last.id, first.id])
        #expect(results.rows.map(\.date) == [now, start])
        #expect(try section(.pending, in: page).rows.isEmpty)
        let today = try input.briefing(since: now)
        #expect(try section(.completed, in: today).rows.map(\.id) == [last.id])
    }

    @Test("继承逾期按实际截止时刻判断，等待依赖已配置标签，议题保留唯一任务和日期")
    func waitingDeadlineAndEvidence() throws {
        let due = F.now.addingTimeInterval(-F.tick)
        let parent = F.task(F.parent, due: due)
        let child = F.task(F.child, status: .doing, tags: [F.wait])
        let exact = F.task("exact", due: F.now)
        let unscheduled = F.task("unscheduled")
        let tasks = [parent, child, exact, unscheduled], parents = [F.child: F.parent]
        let page = try F(tasks, parents: parents).briefing()
        let pending = try section(.pending, in: page)
        #expect(Set(pending.rows.map(\.id)) == [child.id, exact.id, unscheduled.id])
        #expect(try section(.waiting, in: page).rows.map(\.id) == [child.id])
        let late = try section(.overdue, in: page)
        #expect(late.rows.map(\.id) == [child.id] && late.rows.first?.date == due)
        let agenda = try section(.agenda, in: page)
        #expect(agenda.rows.filter { $0.id == child.id }.count == 1)
        #expect(agenda.rows.first?.id == child.id && agenda.rows.first?.date == due)
        #expect(Set(agenda.rows.map(\.id)).isSubset(of: Set(pending.rows.map(\.id))))
        for row in agenda.rows {
            #expect(row.id == row.item.id && !row.title.isEmpty && !row.dateLabel.isEmpty)
            #expect(row.source.contains(row.item.title) && row.source.contains(row.project))
            #expect(row.source.contains(row.item.origin.label) && row.source.contains(PlanReport.Format.date(row.date)))
            #expect(!row.source.contains(F.note) && !row.title.contains(F.note))
        }
        let unbound = try F(tasks, parents: parents, rules: .init()).briefing()
        #expect(try section(.waiting, in: unbound).rows.isEmpty)
    }

    @Test("唯一子项取消后，上级仍保留等待标签和继承逾期，普通行动列表保留原有层级")
    func cancelledDescendant() throws {
        let due = F.now.addingTimeInterval(-F.tick)
        let parent = F.task(F.parent, due: due)
        let child = F.task(F.child, tags: [F.wait])
        let cancelled = F.task(F.grandchild, status: .cancelled)
        let items = [parent, child, cancelled]
        let before = try F([parent, child], parents: [F.child: F.parent])
        let after = try F(items, parents: [F.child: F.parent, F.grandchild: F.child])
        for input in [before, after] {
            let page = try input.briefing()
            for kind in [CustomerBriefing.Kind.pending, .waiting, .overdue, .agenda] {
                let rows = try section(kind, in: page).rows
                #expect(rows.map(\.id) == [child.id])
                #expect(rows.map(\.date) == [due])
            }
        }
        let standard = try ActionSnapshot(items: items, catalog: after.catalog, rules: after.snapshot.rules, now: F.now)
        #expect(standard.actions[child.id] == nil)
        #expect(throws: Problem.self) { try CustomerBriefing(scope: after.scope, snapshot: standard, since: F.today) }
        let middle = F.task(F.child, status: .cancelled)
        let visible = F.task(F.grandchild)
        let nested = try F([parent, middle, visible], parents: after.catalog.parents).briefing()
        #expect(try section(.pending, in: nested).rows.map(\.id) == [visible.id])
    }

    @Test("旧副本缺少可用性元数据时保留已知上级截止，不推断等待")
    func legacyAncestorDeadline() throws {
        let due = F.now.addingTimeInterval(-F.tick)
        let parent = F.task(F.parent, due: due)
        let child = F.task(F.child, tags: [F.wait])
        let input = try F([parent, child], parents: [F.child: F.parent]) { $0.taskMeta = nil }
        let page = try input.briefing()
        #expect(input.snapshot.actions[child.id]?.state == .unknown)
        #expect(try section(.overdue, in: page).rows.map(\.date) == [due])
        #expect(try section(.waiting, in: page).rows.isEmpty)
    }

    @Test("等待标签删除或不再暂停时提示无法核对，未设置与有效绑定分别处理")
    func waitingTagAvailability() throws {
        let task = F.task(F.child, tags: [F.wait])
        let removed = try F([task], rules: ActionRules(waitingTag: F.removed))
        let changed = try F([task]) {
            $0.tagMeta?[F.wait.id] = .init(status: .active, allowsNextAction: true)
        }
        for input in [removed, changed] {
            let page = try input.briefing()
            #expect(try section(.waiting, in: page).rows.isEmpty)
            #expect(page.notices.contains { $0.contains(F.unavailableTag) })
        }
        let valid = try F([task]).briefing(), unbound = try F([task], rules: .init()).briefing()
        #expect(try section(.waiting, in: valid).rows.map(\.id) == [task.id])
        #expect(!valid.notices.contains { $0.contains(F.unavailableTag) })
        #expect(!unbound.notices.contains { $0.contains(F.unavailableTag) })
    }

    @Test("本机时刻优先于同日同步时刻，继承与独立计划的显示和排序一致", arguments: [true, false])
    func manualClock(inherited: Bool) throws {
        let morning = try #require(F.morning.exactDate(on: F.today))
        let noon = try #require(F.noon.exactDate(on: F.today))
        let afternoon = try #require(F.afternoon.exactDate(on: F.today))
        var parent = F.task(F.parent), synced = F.task(F.grandchild)
        parent.planned = F.today
        parent.remotePlan = F.today
        parent.plannedClock = F.afternoon
        synced.planned = F.today
        synced.remotePlan = F.today
        let local = PlanItem(title: F.local, planned: F.today, project: F.project, plannedClock: F.noon)
        let child = F.task(F.child)
        let rows = inherited ? [parent, child, synced, local] : [parent, synced, local]
        let sample = try F(rows, parents: inherited ? [F.child: F.parent] : [:], sources: .all) {
            $0.plannedDates = [F.parent: morning, F.grandchild: morning]
        }
        let pending = try section(.pending, in: sample.briefing()).rows
        #expect(pending.map(\.id) == [synced.id, local.id, inherited ? child.id : parent.id])
        #expect(pending.map(\.date) == [morning, noon, afternoon])
    }

    @Test("手动时刻落在夏令时缺口时只保留计划日，不回退到旧同步时刻")
    func invalidManualClock() throws {
        let zone = try #require(TimeZone(identifier: F.zone))
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let day = try #require(calendar.date(from: F.spring))
        let synced = try #require(F.morning.exactDate(on: day, in: zone))
        var item = F.task(F.child)
        item.planned = day
        item.plannedClock = F.gap
        let sample = try F([item])
        let schedule = OmniPlanSchedule(day: day, time: synced, inherited: false)
        #expect(sample.scope.plannedTime(for: item, schedule: schedule, in: zone) == nil)
    }

    @Test("全部推迟按当前来源和有效末级判断，不受历史父任务下开放子项影响")
    func deferredVisibleLeaves() throws {
        let rules = ActionRules(stalled: ActionRules.Limits.stale.lowerBound)
        let cutoff = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -rules.stalled, to: F.now))
        let old = F.task(F.delivered, status: .done, completed: cutoff)
        let deferred = F.task(F.parent)
        let cancelled = F.task(F.child, status: .cancelled)
        let history = F.task(F.past), historicalChild = F.task(F.grandchild)
        let local = PlanItem(title: F.local, project: F.project)
        let items = [old, deferred, cancelled, history, historicalChild, local]
        func input(_ sources: CustomerSources) throws -> F {
            try F(items, parents: [F.child: F.parent, F.grandchild: F.past], historical: [F.past, F.delivered],
                  sources: sources, rules: rules) {
                $0.taskMeta?[F.parent] = .init(deferDate: F.now.addingTimeInterval(F.tick))
            }
        }
        let remote = try input(.omni)
        #expect(remote.snapshot.projects[F.project.id]?.open == [deferred.id])
        #expect(try section(.stalled, in: remote.briefing()).rows.isEmpty)
        let mixed = try input(.all)
        #expect(mixed.snapshot.projects[F.project.id]?.available == [local.id])
        #expect(try section(.stalled, in: mixed.briefing()).total == 1)
    }

    @Test("停滞使用完整项目历史，刚好到阈值只取一个待办，近期交付或完成时间不明时不误报")
    func stalledHistory() throws {
        let rules = ActionRules(stalled: ActionRules.Limits.stale.lowerBound)
        let cutoff = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -rules.stalled, to: F.now))
        let open = [F.task("first"), F.task("second")]
        let previous = F.task("previous", status: .done, completed: cutoff)
        let page = try F(open + [previous], rules: rules).briefing()
        #expect(try section(.completed, in: page).rows.isEmpty)
        let stalled = try section(.stalled, in: page)
        #expect(stalled.total == 1)
        let evidence = try #require(stalled.rows.first)
        #expect(open.contains(evidence.item) && evidence.date == cutoff)
        let recent = F.task("recent", status: .done, completed: cutoff.addingTimeInterval(F.tick))
        for rows in [[previous], open + [previous, recent], open + [previous, F.task("unknown", status: .done)]] {
            let result = try F(rows, rules: rules).briefing()
            #expect(try section(.stalled, in: result).rows.isEmpty)
        }
        let tagged = F.task("tagged", tags: [F.wait])
        let local = PlanItem(title: "补充交付", status: .done, completed: F.now, project: F.project)
        let tasks = [previous, tagged, local]
        let remote = try F(tasks, tagID: F.wait.id, rules: rules).briefing()
        #expect(try section(.stalled, in: remote).rows.map(\.id) == [tagged.id])
        let mixed = try F(tasks, sources: .all, tagID: F.wait.id, rules: rules).briefing()
        #expect(try section(.completed, in: mixed).rows.isEmpty)
        #expect(try section(.stalled, in: mixed).rows.isEmpty)
    }

    @Test("限制客户、子项目、来源、标签和工作范围，同名项目按标识隔离，本地旧路径不外露")
    func scopedEvidence() throws {
        let nested = F.task("nested", tags: [F.wait]), direct = F.task("direct", project: F.direct)
        let outside = F.task("outside", project: F.other, due: F.today, tags: [F.wait])
        let stale = PlanFacet(id: F.project.id, path: [F.oldPath])
        let local = PlanItem(title: "本地核对", project: stale)
        let markdown = PlanItem(title: "清单验收", origin: .markdown, status: .done, completed: F.now,
                                key: EntryKey(library: UUID(), document: UUID()), project: stale,
                                markdown: .init(line: 1, text: F.note, heading: nil))
        let tasks = [nested, direct, outside, local, markdown]
        let all = try F(tasks).briefing()
        #expect(try Set(section(.pending, in: all).rows.map(\.id)) == [nested.id, direct.id])
        #expect(try section(.completed, in: all).rows.isEmpty)
        #expect(!all.sections.flatMap(\.rows).contains { $0.id == outside.id })
        let mixed = try F(tasks, projectID: F.project.id, sources: .all).briefing()
        #expect(try Set(section(.pending, in: mixed).rows.map(\.id)) == [nested.id, local.id])
        #expect(try section(.completed, in: mixed).rows.map(\.id) == [markdown.id])
        for row in mixed.sections.flatMap(\.rows) {
            #expect(row.project.contains(F.project.name) && !row.source.contains(F.oldPath))
        }
        let tagged = try F(tasks, sources: .all, tagID: F.wait.id).briefing()
        #expect(Set(tagged.sections.flatMap(\.rows).map(\.id)) == [nested.id])
        let work = PlanWorkScope(excludedProjects: [F.project.id])
        let restricted = try F(tasks, sources: .all, work: work).briefing()
        #expect(Set(restricted.sections.flatMap(\.rows).map(\.id)) == [direct.id])
        #expect(throws: Problem.self) { try F(tasks, projectID: F.project.id, work: work) }
        #expect(throws: Problem.self) { try F(tasks, projectID: F.other.id) }
    }

    @Test("已放弃项目不进入简报，已完成项目保留可核对成果并排除遗留待办")
    func closedProjects() throws {
        let result = F.task("result", status: .done, completed: F.now)
        let tasks = [result, F.task("obsolete", due: F.now.addingTimeInterval(-F.tick), tags: [F.wait])]
        #expect(try F(tasks, projectStatus: .dropped).briefing().isEmpty)
        let closed = try F(tasks, projectStatus: .done).briefing()
        #expect(try section(.completed, in: closed).rows.map(\.id) == [result.id])
        #expect(Set(closed.sections.flatMap(\.rows).map(\.id)) == [result.id])
    }

    @Test("历史实例、历史父任务下的普通子项和失联记录不生成跟进，历史完成只作成果")
    func historicalOccurrences() throws {
        let due = F.now.addingTimeInterval(-F.tick)
        var missing = F.task("missing", due: due, tags: [F.wait])
        missing.missing = true
        let delivered = F.task(F.delivered, status: .done, completed: F.now)
        let historical: Set<String> = [F.past, F.parent, F.occurrence, F.delivered]
        let open = [F.past, F.parent, F.child, F.occurrence].map { F.task($0, due: due, tags: [F.wait]) }
        let page = try F(open + [missing, delivered], parents: [F.child: F.parent], historical: historical).briefing()
        let completed = try section(.completed, in: page)
        #expect(completed.rows.map(\.id) == [delivered.id] && completed.rows.first?.isHistorical == true)
        for group in page.sections where group.kind != .completed {
            #expect(group.total == .zero)
        }
    }

    @Test("待办截断不影响议题优先级，分组独立保留总数和省略提示")
    func rowLimit() throws {
        let limit = CustomerBriefing.Limits.rows
        let items = (Int.zero..<limit).map { F.task(F.prefix + String($0)) }
        let exact = try F(items).briefing()
        #expect(try section(.pending, in: exact).omitted == .zero)
        let tail = F.task("tail", tags: [F.wait])
        let overflow = try F(items + [tail]).briefing()
        let pending = try section(.pending, in: overflow)
        #expect(pending.rows.count == limit && pending.omitted == 1)
        #expect(!pending.rows.contains { $0.id == tail.id })
        let agenda = try section(.agenda, in: overflow)
        #expect(agenda.rows.count == CustomerBriefing.Limits.agenda && agenda.rows.first?.id == tail.id)
        for group in [pending, agenda] {
            #expect(group.total == items.count + 1 && group.omitted == group.total - group.rows.count)
            #expect(overflow.notices.contains { $0.contains(group.title) && $0.contains(String(group.omitted)) })
        }
    }

    @Test("快照时刻或源任务已变，复盘标识重复时拒绝返回混合数据")
    func staleOrDuplicateEvidence() throws {
        let original = F.task("original")
        let input = try F([original])
        var edited = original
        edited.title = F.oldPath
        let later = try F([original], now: F.now.addingTimeInterval(F.tick))
        let changed = try F([edited])
        for snapshot in [later.snapshot, changed.snapshot] {
            #expect(throws: Problem.self) { try CustomerBriefing(scope: input.scope, snapshot: snapshot, since: F.today) }
        }
        var duplicate = F.task("duplicate")
        duplicate.reviewID = original.reviewIdentity
        let ambiguous = try F([original, duplicate])
        #expect(throws: Problem.self) { try ambiguous.briefing() }
    }

    @Test("空数据保留分组，非法日期和取消请求不返回简报")
    func emptyInvalidAndCancelled() async throws {
        let input = try F([])
        let empty = try input.briefing()
        #expect(empty.isEmpty)
        for kind in [CustomerBriefing.Kind.completed, .pending, .waiting, .overdue, .stalled, .agenda] {
            let result = try section(kind, in: empty)
            #expect(result.rows.isEmpty && result.total == .zero && result.omitted == .zero)
        }
        let tomorrow = PlanFilter(scope: .day, focus: F.now).interval.end
        for date in [F.now.addingTimeInterval(F.tick), tomorrow, Date(timeIntervalSinceReferenceDate: .nan),
                     .distantPast, .distantFuture] {
            #expect(throws: Problem.self) { try input.briefing(since: date) }
        }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try input.briefing()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
