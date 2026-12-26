import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限标签和日期契约")
struct PlanQuadrantTests {
    private let config = PlanQuadrantConfig(parentTagID: "parent", tagIDs: [.q1: "first", .q2: "second",
                                                                           .q3: "third", .q4: "fourth"])
    private let one = PlanFacet(id: "first", path: ["已改名"])
    private let two = PlanFacet(id: "second", path: ["已移动", "新位置"])

    @Test func optionalArchiveAndValidation() throws {
        let bytes = try JSONEncoder().encode(PlanPreferences())
        #expect(try JSONDecoder().decode(PlanPreferences.self, from: bytes).quadrantConfig == nil)
        var prefs = PlanPreferences(quadrantConfig: config)
        try prefs.validate()
        #expect(try JSONDecoder().decode(PlanPreferences.self, from: JSONEncoder().encode(prefs)) == prefs)
        for bad in ["", "first", "parent", "illegal\nid"] {
            prefs.quadrantConfig?.tagIDs[.q2] = bad
            #expect(throws: (any Error).self) { try prefs.validate() }
        }
    }

    @Test func localSubtaskQuadrantInheritance() throws {
        let parentTagID = try #require(config.parentTagID)
        let parent = PlanItem(title: "Parent", tags: [one])
        let child = PlanItem(title: "Child", localParentID: parent.id)
        let grandchild = PlanItem(title: "Grandchild", localParentID: child.id)
        let q2Child = PlanItem(title: "Q2 Child", tags: [two], localParentID: parent.id)
        let q2Grandchild = PlanItem(title: "Q2 Grandchild", localParentID: q2Child.id)
        let groupOnly = PlanItem(title: "Group Only", tags: [PlanFacet(id: parentTagID, path: ["四象限"])],
                                 localParentID: parent.id)
        let page = try PlanQuadrantProjection.build(items: [child, grandchild, parent, q2Child, q2Grandchild,
                                                            groupOnly],
                                                    preferences: .init(), filter: .init(), catalog: nil,
                                                    config: config)
        #expect(Set((page.buckets[.q1] ?? []).map(\.item.id)) == [parent.id, child.id, grandchild.id])
        #expect(Set((page.buckets[.q2] ?? []).map(\.item.id)) == [q2Child.id, q2Grandchild.id])
        #expect(page.unassigned.map(\.item.id) == [groupOnly.id])
        let projectedChild = try #require(page.buckets[.q1]?.first { $0.item.id == child.id })
        #expect(projectedChild.item.tags.isEmpty)
    }

    @Test func remoteSubtaskInheritsParentQuadrantUnderQuery() throws {
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: ["p", "c"], parents: ["c": "p"])
        let parent = PlanItem(title: "Parent", origin: .omniFocus, tags: [one], remoteID: "p")
        let child = PlanItem(title: "Target Child", origin: .omniFocus, remoteID: "c")
        let page = try PlanQuadrantProjection.build(items: [parent, child], preferences: .init(), filter: .init(),
                                                    catalog: catalog, config: config, query: "Target")
        #expect(page.buckets[.q1]?.map(\.item.id) == [child.id])
        #expect(page.unassigned.isEmpty)
    }

    @Test func subtaskSectionFolding() throws {
        let parent = PlanItem(title: "Parent", tags: [one])
        let child = PlanItem(title: "Child", due: .now, localParentID: parent.id)
        let grandchild = PlanItem(title: "Grandchild", localParentID: child.id)
        let page = try PlanQuadrantProjection.build(items: [child, grandchild, parent],
                                                    preferences: .init(), filter: .init(), catalog: nil,
                                                    config: config)
        let rows = try #require(page.buckets[.q1])
        let groups = try PlanQuadrantSection.groups(rows, mode: .flat, labels: page.projectLabels, unassigned: false)
        let section = try #require(groups.first)
        #expect(section.rows.map(\.id) == [parent.id, child.id, grandchild.id])
        #expect(section.rows.map(\.depth) == [0, 1, 2])
        #expect(section.rows.map(\.hasChildren) == [true, true, false])
        #expect(section.rows.map(\.inherited) == [false, true, true])
        #expect(section.visibleRows(folded: [child.id]).map(\.id) == [parent.id, child.id])
        #expect(section.visibleRows(folded: [parent.id]).map(\.id) == [parent.id])
        let dueGroups = try PlanQuadrantSection.groups(rows, mode: .dueDate, labels: page.projectLabels,
                                                       unassigned: false)
        let dueVisible = Set(dueGroups.flatMap { $0.visibleRows(folded: [parent.id]).map(\.id) })
        #expect(dueVisible.contains(parent.id))
        #expect(dueVisible.contains(child.id))
    }

    @Test func classifyAndRewriteOnlyManagedTags() throws {
        let result = config.classify([two, one])
        #expect(result.quadrant == .q1 && result.conflict)
        #expect(config.classify([]).quadrant == nil)
        #expect(config.classify([.init(id: "parent", path: ["优先级"])]).parentOnly)
        #expect(config.classify([.init(id: "unknown", path: ["Q4"])]).quadrant == nil)
        let ids = ["other", "second", "first", "context", "parent"]
        #expect(try config.rewritten(ids, target: .q1) == ["other", "context", "first"])
        #expect(try config.rewritten(ids, target: nil) == ["other", "context"])
        #expect(try config.rewritten(["third", "other"], target: .q3) == nil)
        #expect(try config.rewritten(["other"], target: nil) == nil)
        let full = (0..<PlanPolicy.maxTags).map { "tag\($0)" }
        #expect(throws: (any Error).self) { try config.rewritten(full, target: .q1) }
        #expect(throws: (any Error).self) { try config.rewritten(["a", "a"], target: .q2) }
        #expect(throws: (any Error).self) { try PlanQuadrantConfig().rewritten([], target: .q3) }
    }

    @Test func synonymsAndAutomaticDiscoveryUseNamesOnlyForRecommendations() throws {
        for name in ["三象限", "第 三 象限", "不重要但紧急", "紧急且不重要", "P-3", "Ⅲ", "Q3 · 紧急不重要"] {
            #expect(PlanQuadrant.matching(name) == .q3)
        }
        #expect(PlanQuadrant.matching("四象限") == .q4)
        #expect(PlanQuadrant.matching("p1.2") == nil)
        let standard = PlanFacet(id: "std", path: ["四象限"])
        let leaves = PlanQuadrant.allCases.map { PlanFacet(id: $0.rawValue, path: standard.path + [$0.title]) }
        let custom = PlanFacet(id: "custom", path: ["子目录", "优先级"])
        let children = ["D", "C", "B", "A"].map { PlanFacet(id: "t" + $0, path: custom.path + [$0]) }
        let tags = [standard] + leaves + [PlanFacet(id: "root", path: ["子目录"]), custom] + children
        let candidates = PlanQuadrantDiscovery.suggestions(tags: tags, exclusive: [custom.id])
        #expect(candidates.first?.parentTagID == custom.id)
        #expect(candidates.first?.tagIDs[.q1] == "tD")
        #expect(candidates.last?.parentTagID == standard.id)
        let flat = [PlanFacet(id: "flat1", path: ["P1"]), PlanFacet(id: "flat3", path: ["III"])]
        #expect(PlanQuadrantDiscovery.suggestions(tags: flat, exclusive: []).first?.tagIDs == [.q1: "flat1", .q3: "flat3"])
        #expect(PlanQuadrantDiscovery.suggestions(tags: [standard], exclusive: []).isEmpty)
        let ambiguous = ["Q1", "重要且紧急", "Q3", "Q4"].enumerated().map {
            PlanFacet(id: "n\($0.offset)", path: standard.path + [$0.element])
        }
        #expect(PlanQuadrantDiscovery.suggestions(tags: [standard] + ambiguous, exclusive: [standard.id]).isEmpty)
        #expect(PlanQuadrantDiscovery.suggestions(tags: [standard] + ambiguous, exclusive: []).isEmpty)
    }

    @Test func allDatesAndHalfOpenCalendarWindows() throws {
        let calendar = PlanPolicy.calendar
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 27)))
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: today))
        let beyond = try #require(calendar.date(byAdding: .day, value: 7, to: today))
        let tasks = [PlanItem(title: "无日期", tags: [one]),
                     PlanItem(title: "下周", planned: next, tags: [one]),
                     PlanItem(title: "今天截止", planned: beyond, due: today, tags: [one]),
                     PlanItem(title: "边界", due: beyond, tags: [one]),
                     PlanItem(title: "已放弃", status: .cancelled, tags: [one]),
                     PlanItem(title: "失联", origin: .omniFocus, tags: [one], remoteID: "stale", missing: true)]
        func titles(_ horizon: PlanQuadrantHorizon) throws -> [String] {
            var value = config
            value.horizon = horizon
            let page = try PlanQuadrantProjection.build(items: tasks, preferences: .init(), filter: .init(scope: .day),
                catalog: nil, config: value, today: today)
            return page.buckets[.q1]?.map(\.item.title) ?? []
        }
        #expect(try titles(.allActive) == ["今天截止", "下周", "边界", "无日期"])
        #expect(try titles(.today) == ["今天截止"])
        #expect(try titles(.currentWeek) == ["今天截止"])
        #expect(try titles(.nextSevenDays) == ["今天截止", "下周"])
        #expect(try titles(.noDate) == ["无日期"])
    }

    @Test func tenThousandTasksAreClassifiedOnce() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { index in
            PlanItem(title: "样本\(index)", tags: index.isMultiple(of: 2) ? [two] : [])
        }
        let clock = ContinuousClock()
        let start = clock.now
        let page = try PlanQuadrantProjection.build(items: rows, preferences: .init(), filter: .init(), catalog: nil,
                                                     config: config)
        print("Quadrant projection (\(rows.count)) \(start.duration(to: clock.now))")
        let graded = try #require(page.buckets[.q2])
        #expect(graded.count == rows.count / 2)
        #expect(Set((graded + page.unassigned).map(\.id)).count == rows.count)
        #expect(throws: (any Error).self) {
            try PlanQuadrantProjection.build(items: rows + rows, preferences: .init(), filter: .init(),
                                             catalog: nil, config: config)
        }
    }
}
