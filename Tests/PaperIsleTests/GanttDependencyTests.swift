import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图依赖推导、折叠端隐藏与连锁延期预览")
struct GanttDependencyTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(calendar.date(byAdding: .day, value: offset, to: monday))
    }

    @Test("自动推导 OmniFocus 顺序项目与任务组链，排除单动作清单，折叠端不画悬空线")
    func sequentialDerivationAndHiddenPredecessors() throws {
        let pSeq = OmniCatalog.Project(id: "p_seq", name: "顺序项目", folderID: nil, status: .active, sequential: true)
        let pSingle = OmniCatalog.Project(id: "p_single", name: "单动作清单", folderID: nil, status: .active, sequential: false)
        let fSeq = PlanFacet(id: "p_seq", path: ["顺序项目"])
        let fSingle = PlanFacet(id: "p_single", path: ["单动作清单"])

        let s1 = PlanItem(title: "步骤一", origin: .omniFocus, planned: monday, project: fSeq, remoteID: "s1", remotePlan: monday)
        let s2 = PlanItem(title: "步骤二", origin: .omniFocus, planned: try day(1), project: fSeq, remoteID: "s2", remotePlan: try day(1))
        let x1 = PlanItem(title: "杂项一", origin: .omniFocus, planned: monday, project: fSingle, remoteID: "x1", remotePlan: monday)
        let x2 = PlanItem(title: "杂项二", origin: .omniFocus, planned: try day(1), project: fSingle, remoteID: "x2", remotePlan: try day(1))

        let all = [s1, s2, x1, x2]
        let catalog = OmniCatalog(
            folders: [], projects: [pSeq, pSingle],
            taskIDs: ["s1", "s2", "x1", "x2"], parents: [:], tags: [],
            plannedDates: ["s1": monday, "s2": try day(1), "x1": monday, "x2": try day(1)],
            displayOnly: [],
            completionStates: Dictionary(uniqueKeysWithValues: ["s1", "s2", "x1", "x2"].map {
                ($0, OmniCatalog.CompletionState(repeating: false, past: false, modified: nil))
            }),
            taskMeta: Dictionary(uniqueKeysWithValues: ["s1", "s2", "x1", "x2"].map {
                ($0, OmniCatalog.TaskMeta(availability: .available, sequential: false))
            })
        )

        let graph = GanttDependencyGraph(items: all, catalog: catalog, explicit: [], includeSequential: true)
        // Only s1 -> s2 is generated; singleton list x1, x2 has no sequential edge.
        #expect(graph.edges.count == 1)
        #expect(graph.edges.first?.predecessorID == s1.id && graph.edges.first?.successorID == s2.id)
        #expect(graph.edges.first?.origin == .omniSequential)

        let reverse = PlanDependency(predecessorID: s2.id, successorID: s1.id)
        let cycle = GanttDependencyGraph(items: all, catalog: catalog, explicit: [reverse])
        #expect(cycle.hasCycle)
        let blocked = cycle.cascadePreview(from: s1.id, newEstimatedEnd: monday,
                                           items: all, catalog: catalog, settings: .init())
        #expect(blocked.blocked && blocked.impacts.isEmpty && !blocked.hasLocalSafeImpacts)

        // When s1 is hidden/folded out of visibleIDs, hiddenPredecessorCount == 1 and no dangling arrow is built.
        #expect(graph.hiddenPredecessorCount(for: s2.id, visibleIDs: [s2.id]) == 1)
        #expect(graph.hiddenPredecessorCount(for: s2.id, visibleIDs: [s1.id, s2.id]) == 0)
    }

    @Test("分支汇合按最晚结束顺延，越界不返回部分日期")
    func diamond() throws {
        let start = PlanItem(title: "起", planned: monday)
        let short = PlanItem(title: "短", planned: monday)
        let long = PlanItem(title: "长", planned: monday, durationDays: 3)
        let end = PlanItem(title: "终", planned: monday)
        let tasks = [start, short, long, end]
        let edges = [short, long].flatMap { middle in
            [PlanDependency(predecessorID: start.id, successorID: middle.id),
             PlanDependency(predecessorID: middle.id, successorID: end.id)]
        }
        for links in [edges, Array(edges.reversed())] {
            let graph = GanttDependencyGraph(items: tasks, catalog: nil, explicit: links)
            let result = graph.cascadePreview(from: start.id, newEstimatedEnd: monday, items: tasks,
                                              catalog: nil, settings: .init())
            #expect(result.impacts.count == 3)
            #expect(result.impacts.first { $0.id == end.id }?.deltaDays == 4)
            let late = graph.cascadePreview(from: start.id, newEstimatedEnd: PlanPolicy.latest,
                                            items: tasks, catalog: nil, settings: .init())
            #expect(late.blocked && late.impacts.isEmpty)
        }
    }

    @Test("连锁延期预览计算下游推挤天数，区分本机/外部与超截止，绝不静默修改外部任务")
    func cascadePreviewPropagation() throws {
        let t1 = PlanItem(title: "前端", planned: monday, durationDays: 2)
        let t2 = PlanItem(title: "联调", planned: try day(2), due: try day(10), durationDays: 2)
        let t3 = PlanItem(title: "外部验收", origin: .omniFocus, planned: try day(4), due: try day(5),
                          remoteID: "r_ext", remotePlan: try day(4))
        let dep1 = PlanDependency(predecessorID: t1.id, successorID: t2.id)
        let dep2 = PlanDependency(predecessorID: t2.id, successorID: t3.id)

        let graph = GanttDependencyGraph(items: [t1, t2, t3], catalog: nil, explicit: [dep1, dep2])
        // Push t1 so it finishes on day(4) (Wed->Fri): t2 must move to day(5) (+3d, finishes day(6)), t3 must move to day(7) (+3d, dueConflict with day(5) & isRemote!)
        let preview = graph.cascadePreview(
            from: t1.id, newEstimatedEnd: try day(4), items: [t1, t2, t3],
            catalog: nil, settings: .init(), calendar: calendar
        )
        #expect(preview.impacts.count == 2)
        let impact2 = try #require(preview.impacts.first { $0.id == t2.id })
        let impact3 = try #require(preview.impacts.first { $0.id == t3.id })
        #expect(impact2.suggestedStart == (try day(5)) && impact2.deltaDays == 3 && !impact2.dueConflict && !impact2.isRemote)
        #expect(impact3.suggestedStart == (try day(7)) && impact3.deltaDays == 3 && impact3.dueConflict && impact3.isRemote)
        #expect(preview.hasLocalSafeImpacts && preview.hasRemoteImpacts)
    }
}

extension GanttDependencyTests {
    @Test func scopedPredecessors() throws {
        let target = PlanItem(title:"目标"), next = PlanItem(title:"已选"), unlinked = PlanItem(title:"其他")
        let remote = ActionFixture.item("hidden")
        let dependencies = [next,remote].map { PlanDependency(predecessorID:$0.id,successorID:target.id) }
        func choices(_ enabled: Bool, filter: PlanFilter = .init(), prefs: PlanPreferences = .init()) throws -> GanttDependencyChoices {
            try GanttDependencyChoices(input:.init(version:UUID(),filter:filter,enabled:enabled,visibility:""),
                target:target,items:[unlinked,next,target,remote],catalog:ActionFixture.catalog([remote]),
                preferences:prefs,dependencies:dependencies)
        }
        let all = try choices(true)
        #expect(all.linked == [next.id,remote.id])
        let local = try choices(false)
        #expect(local.linked == [next.id] && local.rows == [next,unlinked])
        #expect(local.matching("hidden").isEmpty)
        #expect(local.matching("其他") == [unlinked])
        #expect(local.matching("非法\n").isEmpty)
        #expect(try choices(true,filter:.init(source:.local)).rows == local.rows)
        #expect(throws: Problem.self) { try choices(true,filter:.init(source:.omniFocus)) }
        var prefs = PlanPreferences()
        prefs.workScope.excludedProjects = [ActionFixture.facet.id]
        #expect(try choices(true,prefs:prefs).rows == local.rows)
    }

    @MainActor @Test func staleDependencyPickerCannotEdit() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home)
        let target = PlanItem(title:"目标"), first = PlanItem(title:"前置")
        for item in [target,first] { try store.save(item,replacing:nil) }
        let input = GanttDependencyChoices.Input(version:store.generation,filter:.init(),enabled:false,visibility:"")
        let picker = try GanttDependencyChoices(input:input,target:target,items:store.items,catalog:nil,
                                               preferences:store.preferences,dependencies:[])
        #expect(throws: Problem.self) { try picker.toggle(target,enabled:true,store:store,current:input) }
        try picker.toggle(first,enabled:true,store:store,current:input)
        #expect(throws: Problem.self) { try picker.toggle(first,enabled:true,store:store,current:input) }
        #expect(store.dependencies.count == 1)
    }
}

extension GanttDependencyTests {
    @Test func lagHonorsUnchangedBranchesAndManualDays() throws {
        let a = PlanItem(title:"起",planned:monday)
        let b = PlanItem(title:"另一支",planned:try day(5),durationDays:3)
        let c = PlanItem(title:"汇合",planned:try day(1))
        let d = PlanItem(title:"人工后排",planned:try day(16))
        let items = [a,b,c,d]
        let links = [(a,c),(b,c),(c,d)].map { PlanDependency(predecessorID:$0.0.id,successorID:$0.1.id) }
        let lags = [links[0].id:1,links[1].id:2]
        for order in [links,Array(links.reversed())] {
            let graph = GanttDependencyGraph(items:items,catalog:nil,explicit:order)
            let plan = graph.cascadePreview(from:a.id,newEstimatedEnd:try day(2),items:items,catalog:nil,
                                            settings:.init(),lags:lags)
            #expect(!plan.blocked && plan.impacts.map(\.id) == [c.id])
            #expect(plan.impacts.first?.suggestedStart == (try day(10)))
            let hidden = graph.cascadePreview(from:a.id,newEstimatedEnd:monday,items:items,catalog:nil,
                                               settings:.init(),lags:lags,allowed:[a.id,c.id,d.id])
            #expect(hidden.blocked && hidden.impacts.isEmpty)
            for bad in [[UUID():1],[links[0].id:Int.max],[links[0].id: -1]] {
                #expect(graph.cascadePreview(from:a.id,newEstimatedEnd:monday,items:items,catalog:nil,
                                              settings:.init(),lags:bad).blocked)
            }
        }
    }

    @Test func lagUsesCivilDaysAndSkippedChangesDoNotCascade() throws {
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = try #require(TimeZone(identifier:"America/New_York"))
        let march = try #require(cal.date(from:.init(year:2026,month:3,day:7,hour:9)))
        let next = try #require(GanttLagPolicy.earliest(after:march,days:1,calendar:cal))
        #expect(cal.component(.day,from:next) == 9 && cal.component(.hour,from:next) == 0)
        #expect(GanttLagPolicy.earliest(after:PlanPolicy.latest,days:1,calendar:cal) == nil)
        let a = PlanItem(title:"起",planned:monday)
        let b = PlanItem(title:"冲突",planned:monday,due:monday)
        let c = PlanItem(title:"下游",planned:monday)
        let links = [(a,b),(b,c)].map { PlanDependency(predecessorID:$0.0.id,successorID:$0.1.id) }
        let graph = GanttDependencyGraph(items:[a,b,c],catalog:nil,explicit:links)
        let plan = graph.cascadePreview(from:a.id,newEstimatedEnd:monday,items:[a,b,c],catalog:nil,settings:.init())
        #expect(plan.impacts.count == 2 && plan.localChanges.isEmpty)
        #expect(plan.impacts.last?.dependsOnSkipped == true)
    }

    @MainActor @Test func reviewedLagMustMatchAtBatchPublication() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home)
        let seed = PlanItem(title:"起",planned:monday)
        let second = PlanItem(title:"下游",planned:monday,plannedClock:.init(hour:9,minute:30))
        let third = PlanItem(title:"收尾",planned:monday)
        for item in [seed,second,third] { try store.save(item,replacing:nil) }
        let first = try #require(store.items.first { $0.id == seed.id })
        let links = [(first,second),(second,third)].map { PlanDependency(predecessorID:$0.0.id,successorID:$0.1.id) }
        try store.saveDependencies(links,version:store.generation)
        let version = store.generation, target = try day(2)
        let input = GanttCascadePlan.Input(scope:.init(version:version,filter:.init(),enabled:false,visibility:""),
                                           projects:[],zone:.current,end:target)
        func load() throws -> GanttCascadePlan {
            try GanttCascadePlan(input:input,source:first,items:store.items,catalog:nil,
                                  preferences:store.preferences,dependencies:links,home:home)
        }
        let change = try GanttMove(item:first,target:target,version:version,store:store)
        let old = try load()
        #expect(old.preview.localChanges.count == 2)
        _ = try GanttLagArchive(home:home).set(2,edge:links[0],replacing:old.lags,store:store)
        #expect(throws: Problem.self) {
            try change.saveLocalShift(day:target,syncDue:false,durationDays:nil,reason:"测试",store:store,
                                      cascade:old.preview.localChanges,review:old)
        }
        var updated = first
        updated.planned = target
        let batch = [(before:first,after:updated,reason:"测试")]
        #expect(throws: Problem.self) { try store.commitBatch(batch,version:version,checking:old.lags) }
        #expect(throws: Problem.self) { try store.commitBatch(batch + batch,version:version) }
        let current = try load()
        let wrongGraph = try GanttCascadePlan(input:input,source:first,items:store.items,catalog:nil,
                                               preferences:store.preferences,dependencies:[links[0]],home:home)
        #expect(throws: Problem.self) {
            try change.saveLocalShift(day:target,syncDue:false,durationDays:nil,reason:"测试",store:store,
                                      cascade:wrongGraph.preview.localChanges,review:wrongGraph)
        }
        #expect(throws: Problem.self) {
            try change.saveLocalShift(day:target,syncDue:false,durationDays:nil,reason:"测试",store:store,
                                      cascade:Array(current.preview.localChanges.prefix(1)),review:current)
        }
        #expect(store.generation == version && store.items.allSatisfy { $0.planned == monday })
        try change.saveLocalShift(day:target,syncDue:false,durationDays:nil,reason:"测试",store:store,
                                  cascade:current.preview.localChanges,review:current)
        let reopened = PlanStore(home:home)
        #expect(reopened.items.first(where: { $0.id == second.id })?.planned == (try day(5)))
        #expect(reopened.items.first(where: { $0.id == second.id })?.plannedClock == second.plannedClock)
        #expect(reopened.items.first(where: { $0.id == third.id })?.planned == (try day(6)))
    }
}

extension GanttDependencyTests {
    @Test func inheritedConstraintsAndRetainedClock() throws {
        let start = PlanItem(title: "开始", planned: monday)
        let project = PlanFacet(id: "p1", path: ["项目"])
        let parent = PlanItem(title: "组", origin: .omniFocus, planned: monday, due: try day(7),
                              project: project, remoteID: "group")
        let remote = PlanItem(title: "外部", origin: .omniFocus, planned: monday,
                              project: project, remoteID: "child", plannedClock: .init(hour: 9, minute: 0))
        let end = PlanItem(title: "后续", planned: monday)
        let rows = [start, parent, remote, end]
        let links = [PlanDependency(predecessorID: start.id, successorID: remote.id),
                     PlanDependency(predecessorID: remote.id, successorID: end.id)]
        var p = OmniCatalog.Project(id: "p1", name: "项目", folderID: nil, status: .active)
        p.deferDate = try day(2)
        var meta = OmniCatalog.TaskMeta(deferDate: try day(1))
        meta.effectiveDeferDate = try day(3)
        meta.effectiveDueDate = try day(5)
        let deferred = try #require(calendar.date(bySettingHour: 10, minute: 0, second: 0, of: day(4)))
        let catalog = OmniCatalog(folders: [], projects: [p], taskIDs: ["group", "child"],
            parents: ["child": "group"], tags: [],
            taskMeta: ["group": .init(deferDate: deferred), "child": meta])
        let graph = GanttDependencyGraph(items: rows, catalog: catalog, explicit: links)
        let result = graph.cascadePreview(from: start.id, newEstimatedEnd: monday, items: rows,
                                          catalog: catalog, settings: .init())
        #expect(result.impacts.count == 2)
        let impact = try #require(result.impacts.first)
        #expect(impact.suggestedStart == (try day(5)))
        #expect(impact.deadline == (try day(5)))
        #expect(impact.deferredUntil == deferred)
        #expect(!impact.dueConflict && impact.isRemote)
        #expect(result.impacts.last?.dependsOnSkipped == true)
        #expect(result.localChanges.isEmpty)
        let index = GanttDateBounds.Index(items: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), catalog: catalog)
        let bounds = try index.resolve(remote)
        #expect(throws: Problem.self) {
            try bounds.validate(day: day(4), clock: remote.plannedClock, due: nil, zone: .current)
        }
        try bounds.validate(day: day(4), clock: nil, due: nil, zone: .current, exact: deferred)
        #expect(throws: Problem.self) {
            try bounds.validate(day: day(6), clock: nil, due: nil, zone: .current)
        }
    }

    @Test func dateOnlyParentCannotMaskTimedDeadline() throws {
        let timed = try #require(PlanClock(hour: 10, minute: 0).exactDate(on: monday))
        let bounds = GanttDateBounds(inheritedDue: monday)
        #expect(bounds.deadline(timed) == timed)
        #expect(GanttDateBounds(inheritedDue: timed).deadline(monday) == timed)
        #expect(throws: Problem.self) {
            try bounds.validate(day: monday, clock: .init(hour: 11, minute: 0), due: timed, zone: .current)
        }
    }

    @Test func allImpactsAndInheritedLocalDeadline() throws {
        let start = PlanItem(title: "起", planned: monday)
        let parent = PlanItem(title: "父级", due: try day(1))
        let rows = (0..<12).map { PlanItem(title: "条目\($0)", planned: monday,
                                            localParentID: $0 == 0 ? parent.id : nil) }
        let items = rows + [start, parent]
        let links = rows.map { PlanDependency(predecessorID: start.id, successorID: $0.id) }
        let graph = GanttDependencyGraph(items: items, catalog: nil, explicit: links)
        let result = graph.cascadePreview(from: start.id, newEstimatedEnd: try day(1), items: items,
                                          catalog: nil, settings: .init())
        #expect(result.impacts.count == rows.count)
        #expect(result.localChanges.count == rows.count - 1)
        #expect(result.impacts.first { $0.id == rows[0].id }?.dueConflict == true)
    }
}
