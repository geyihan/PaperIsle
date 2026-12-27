import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图独立依赖间隔")
struct GanttLagTests {
    @MainActor @Test func compareAndReplaceKeepsLegacyPlanUnchanged() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home)
        let a = PlanItem(title:"私有标题",note:"私有正文"), b = PlanItem(title:"后置")
        for item in [a,b] { try store.save(item,replacing:nil) }
        let edge = PlanDependency(predecessorID:a.id,successorID:b.id)
        try store.saveDependencies([edge],version:store.generation)
        let version = store.generation
        let archive = GanttLagArchive(home:home)
        let file = home.appending(path:GanttLagPolicy.file)
        let plan = home.appending(path:PlanArchivePolicy.file)
        let bytes = try Data(contentsOf:plan)
        let input = try archive.read(version:version,items:store.items,dependencies:store.dependencies)
        #expect(input.days.isEmpty)
        _ = try archive.set(0,edge:edge,replacing:input,store:store)
        #expect(!FileManager.default.fileExists(atPath:file.path))
        for days in [-1,Int.max] {
            #expect(throws: Problem.self) { try archive.set(days,edge:edge,replacing:input,store:store) }
        }
        let edited = try archive.set(3,edge:edge,replacing:input,store:store)
        #expect(edited.days == [edge.id:3])
        // A smart suggestion made against the previous lag cannot bypass the locked comparison.
        let day = try WeekPolicy.decode("2026-12-28")
        let clock = PlanClock(hour: 9, minute: .zero)
        #expect(throws: Problem.self) {
            try store.updateTimeBlock(b, day: day, clock: clock, estimatedMinutes: nil, reason: "",
                                      version: version, checking: input)
        }
        #expect(store.items.contains(b) && store.generation == version)
        #expect(throws: Problem.self) { try archive.set(1,edge:edge,replacing:input,store:store) }
        #expect(try Data(contentsOf:plan) == bytes)
        #expect(store.generation == version)
        let saved = try String(contentsOf:file,encoding:.utf8)
        #expect(!saved.contains(a.title) && !saved.contains(a.note))
        let copy = PlanStore(home:home)
        #expect(copy.issue == nil && copy.dependencies.first?.lagDays == 0)
        let loaded = try archive.read(version:copy.generation,items:copy.items,dependencies:copy.dependencies)
        #expect(loaded.days == edited.days)
        let replaced = PlanDependency(predecessorID:a.id,successorID:b.id)
        #expect(try archive.read(version:version,items:store.items,dependencies:[replaced]).days.isEmpty)
        let reversed = PlanDependency(id:edge.id,predecessorID:b.id,successorID:a.id)
        #expect(try archive.read(version:version,items:store.items,dependencies:[reversed]).days.isEmpty)
        var fresh = a
        fresh.reviewID = UUID()
        #expect(try archive.read(version:version,items:[fresh,b],dependencies:[edge]).days.isEmpty)
        #expect(throws: Problem.self) { try archive.set(1,edge:reversed,replacing:edited,store:store) }
        let reset = try archive.set(0,edge:edge,replacing:edited,store:store)
        #expect(reset.days.isEmpty)
        #expect(throws: Problem.self) { try archive.set(2,edge:edge,replacing:loaded,store:copy) }
        try store.saveDependencies([],version:version)
        #expect(throws: Problem.self) { try archive.set(1,edge:edge,replacing:reset,store:store) }
    }

    @Test func invalidFilesPreserveEvidence() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let archive = GanttLagArchive(home:home)
        let file = home.appending(path:GanttLagPolicy.file)
        let key = GanttLagArchive.Binding(edge:UUID(),from:UUID(),to:UUID(),predecessor:UUID(),successor:UUID())
        func encode(_ values: [Int], schema: Int = GanttLagPolicy.schema) throws -> Data {
            try JSONEncoder().encode(GanttLagArchive.Archive(schema:schema,revision:UUID(),
                entries:values.map { .init(binding:key,days:$0) }))
        }
        for bytes in try [encode([0]),encode([-1]),encode([1,1]),encode([2],schema:Int.max),encode([Int.max]),
                          Data("{".utf8),Data(repeating:0,count:GanttLagPolicy.maxBytes+1)] {
            try bytes.write(to:file)
            #expect(throws: Problem.self) { try archive.read(version:UUID(),items:[],dependencies:[]) }
            #expect(try Data(contentsOf:file) == bytes)
        }
        let target = home.appending(path:"other")
        try FileManager.default.moveItem(at:file,to:target)
        try FileManager.default.createSymbolicLink(at:file,withDestinationURL:target)
        #expect(throws: Problem.self) { try archive.read(version:UUID(),items:[],dependencies:[]) }
    }

    @Test func maximumEntriesFit() throws {
        let entries = (0..<PlanDependencyValidator.maxDependencies).map { _ in
            GanttLagArchive.Record(binding:.init(edge:UUID(),from:UUID(),to:UUID(),predecessor:UUID(),successor:UUID()),
                                   days:GanttLagPolicy.days.upperBound)
        }
        let data = try JSONEncoder().encode(GanttLagArchive.Archive(schema:GanttLagPolicy.schema,
                                                                     revision:UUID(),entries:entries))
        #expect(data.count < GanttLagPolicy.maxBytes)
    }
}
