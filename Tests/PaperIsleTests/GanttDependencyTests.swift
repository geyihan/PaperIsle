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
