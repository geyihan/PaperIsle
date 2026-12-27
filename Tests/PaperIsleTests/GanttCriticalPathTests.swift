import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("关键路径按连通分量推演")
struct GanttCriticalPathTests {
    typealias Path = GanttCriticalPath
    let day: Date
    init() throws { day = try WeekPolicy.decode("2026-12-28") }
    func date(_ offset: Int) throws -> Date {
        try #require(PlanPolicy.calendar.date(byAdding:.day,value:offset,to:day))
    }

    @Test func parallelBranchesAndLag() throws {
        let tasks = (0..<7).map { PlanItem(title:String($0)) }
        let links = [(0,1),(0,2),(1,3),(2,3),(4,5)].map {
            PlanDependency(predecessorID:tasks[$0.0].id,successorID:tasks[$0.1].id)
        }
        let ids = Set(tasks.map(\.id))
        var jobs = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,Path.Job(start:day,duration:1)) })
        jobs[tasks[1].id] = .init(start:day,duration:3)
        for edges in [links,Array(links.reversed())] {
            let graph = GanttDependencyGraph(items:tasks,catalog:nil,explicit:edges)
            let path = try Path(visible:ids,jobs:jobs,graph:graph,lags:[:])
            #expect(path.criticalCount == 5 && path.incompleteCount == 0)
            #expect(path.marks[tasks[6].id] == nil)
            guard case .timed(let timing) = path.marks[tasks[2].id] else { throw PlanPolicy.invalid }
            #expect(timing.earlyStart == (try date(1)))
            #expect(timing.lateEnd == (try date(3)))
            #expect(timing.slack == 2 && !timing.critical)
            let tied = try Path(visible:ids,jobs:jobs,graph:graph,lags:[links[1].id:2])
            #expect(tied.criticalCount == 6)
            guard case .timed(let finish) = tied.marks[tasks[3].id] else { throw PlanPolicy.invalid }
            #expect(finish.earlyEnd == (try date(4)))
        }
    }

    @Test func partialAndUnavailableNeverLeak() throws {
        let tasks = (0..<5).map { PlanItem(title:String($0)) }
        let edges = [(0,1),(1,2),(3,4)].map {
            PlanDependency(predecessorID:tasks[$0.0].id,successorID:tasks[$0.1].id)
        }
        let visible = Set(tasks.map(\.id))
        var jobs = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,Path.Job(start:day,duration:1)) })
        let graph = GanttDependencyGraph(items:tasks,catalog:nil,explicit:edges)
        let partial = try Path(visible:visible.subtracting([tasks[2].id]),jobs:jobs,graph:graph,lags:[:])
        #expect(partial.marks[tasks[2].id] == nil && partial.incompleteCount == 2)
        #expect(partial.criticalCount == 2)
        let cycle = PlanDependency(predecessorID:tasks[2].id,successorID:tasks[0].id)
        let cyclic = GanttDependencyGraph(items:tasks,catalog:nil,explicit:edges + [cycle])
        let result = try Path(visible:visible,jobs:jobs,graph:cyclic,lags:[:])
        #expect(result.incompleteCount == 3 && result.criticalCount == 2)
        jobs[tasks[0].id] = .init(start:PlanPolicy.latest,duration:1)
        #expect(try Path(visible:visible,jobs:jobs,graph:graph,lags:[:]).incompleteCount == 3)
        jobs[tasks[0].id] = nil
        #expect(try Path(visible:visible,jobs:jobs,graph:graph,lags:[:]).incompleteCount == 3)
        #expect(throws: Problem.self) { try Path(visible:visible,jobs:jobs,graph:graph,lags:[UUID():2]) }
    }

    @Test func longChainAndManualFloor() throws {
        let count = PlanDependencyValidator.maxDependencies
        let tasks = (0...count).map { PlanItem(title:String($0)) }
        let links = zip(tasks,tasks.dropFirst()).map { PlanDependency(predecessorID:$0.id,successorID:$1.id) }
        var jobs = Dictionary(uniqueKeysWithValues:tasks.map { ($0.id,Path.Job(start:day,duration:1)) })
        jobs[tasks[1].id] = .init(start:try date(8),duration:1)
        let graph = GanttDependencyGraph(items:tasks,catalog:nil,explicit:links)
        let path = try Path(visible:Set(jobs.keys),jobs:jobs,graph:graph,lags:[:])
        guard case .timed(let first) = path.marks[tasks[0].id] else { throw PlanPolicy.invalid }
        #expect(first.slack == 7)
        #expect(path.criticalCount == count && path.incompleteCount == 0)
    }
}
