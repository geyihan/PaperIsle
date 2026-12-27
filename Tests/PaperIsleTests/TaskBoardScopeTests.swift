import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardScopeTests {
    typealias F = ActionFixture

    @Test func executingLeafIsDistinctFromItsFolderAndEarlierInstance() throws {
        var rows = ["root","nested","waiting","next"].map(F.item)
        rows[2].tags = [F.wait]
        rows[3].reviewID = UUID()
        var catalog = F.catalog(rows, parents: ["nested":"root", "waiting":"nested", "next":"root"])
        catalog.taskMeta?["root"] = .init(sequential: true)
        var rules = ActionRules()
        rules.waitingTag = F.wait.id
        let local = PlanItem(title:"本机")
        let items = rows + [local]
        let board = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: true,
            rules: rules, filter: .init(source: .local), now: F.now)
        #expect(board.order == [rows[2].id, rows[3].reviewIdentity, local.id])
        #expect(board.visible == [local.id])
        #expect(board.cards[rows[2].id]?.action == .waiting)
        #expect(board.cards[rows[2].id]?.parent == "nested")
        #expect(board.cards[rows[3].reviewIdentity]?.action == .blocked)
        #expect(board.cards[rows[3].id] == nil)
        let off = try TaskBoardScope(items: items, catalog: catalog, version: UUID(), enabled: false, now: F.now)
        #expect(off.order == [local.id])
        #expect(off.retained.contains(rows[3].reviewIdentity))
        var prefs = PlanPreferences()
        prefs.workScope.excludedProjects = [F.facet.id]
        let limited = try TaskBoardScope(items: items, catalog: catalog, version: UUID(),
                                         enabled: true, preferences: prefs, now: F.now)
        #expect(limited.order == [local.id])
    }

    @Test func localLeavesAndClosedRows() throws {
        let root = PlanItem(title:"上级")
        var leaf = PlanItem(title:"下级", status:.done, completed:F.now)
        leaf.localParentID = root.id
        let cancelled = PlanItem(title:"放弃",status:.cancelled)
        let board = try TaskBoardScope(items:[root,leaf,cancelled], catalog:nil, version:UUID(), enabled:false, now:F.now)
        #expect(board.order == [leaf.id])
        #expect(board.cards[leaf.id]?.finished == true)
        #expect(board.cards[leaf.id]?.parent == root.title)
    }

    @Test func ambiguityAndScopeLossStopProjection() throws {
        let local = PlanItem(title:"本机")
        var external = F.item("remote")
        external.reviewID = local.id
        #expect(throws: Problem.self) {
            try TaskBoardScope(items:[external,local], catalog:F.catalog([external]), version:UUID(), enabled:true, now:F.now)
        }
        var prefs = PlanPreferences()
        prefs.workScope.includedFolders = ["unknown"]
        #expect(throws: Problem.self) {
            try TaskBoardScope(items:[local], catalog:nil, version:UUID(), enabled:false, preferences:prefs, now:F.now)
        }
    }
}
