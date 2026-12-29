import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目回顾中可用步骤与跟进的上级标题")
struct ProjectReviewHierarchyTests {
    private typealias F = ActionFixture
    private enum Sample {
        static let root = "root", branch = "branch", next = "next"
        static let today = "today", previous = "previous"
        static let before = -1, absent = "absent"
    }

    @Test("可用、积压和等待只显示末级操作，标题沿用直属上级，跟进保持原顺序")
    func actionTitles() throws {
        let root = F.item(Sample.root), branch = F.item(Sample.branch), next = F.item(Sample.next)
        var today = F.item(Sample.today), previous = F.item(Sample.previous)
        today.tags = [F.wait]
        previous.tags = [F.wait]
        let items = [root, branch, today, next, previous]
        var catalog = F.catalog(items, parents: [
            Sample.branch: Sample.root, Sample.next: Sample.branch,
            Sample.today: Sample.root, Sample.previous: Sample.branch
        ])
        let earlier = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.before, to: F.now))
        catalog.taskMeta?[Sample.today] = .init(deferDate: F.now)
        catalog.taskMeta?[Sample.previous] = .init(deferDate: earlier)
        let rules = ActionRules(waitingTag: F.wait.id)
        let snapshot = try ActionSnapshot(items: items, catalog: catalog, rules: rules, now: F.now)
        let allowed = Set([F.facet.id])
        let hierarchy = try PlannerListHierarchy.projectReview(items: items, catalog: catalog,
            work: PlanWorkScope().resolve(catalog: catalog), allowed: allowed)
        let activity = try #require(snapshot.reviewQueue(in: allowed).first)
        #expect(activity.available == [next.id])
        #expect(snapshot.actions[root.id] == nil && snapshot.actions[branch.id] == nil)
        let action = try #require(snapshot.actions[next.id])
        #expect(snapshot.backlog(action).contains(.idle))
        #expect(hierarchy.parentTitle(of: action.id) == branch.title)
        let waiting = try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: allowed, origins: [:])
        #expect(waiting.rows.map(\.id) == [previous.id, today.id])
        #expect(waiting.visible(.today).map(\.id) == [today.id])
        #expect(waiting.rows.compactMap { hierarchy.parentTitle(of: $0.id) } == [branch.title, root.title])
    }

    @Test("空客户、工作范围外和历史实例不显示上级")
    func restricted() throws {
        let root = F.item(Sample.root), next = F.item(Sample.next)
        let items = [root, next]
        var catalog = F.catalog(items, parents: [Sample.next: Sample.root])
        let work = try PlanWorkScope().resolve(catalog: catalog)
        let excluded = try PlanWorkScope(excludedProjects: [F.facet.id]).resolve(catalog: catalog)
        let stale = try PlanWorkScope(includedFolders: [Sample.absent]).resolve(catalog: catalog)
        func parent(_ scope: PlanWorkScope.Resolution, allowed: Set<String>? = nil) throws -> String? {
            try PlannerListHierarchy.projectReview(items: items, catalog: catalog, work: scope, allowed: allowed)
                .parentTitle(of: next.id)
        }
        #expect(try parent(work) == root.title)
        #expect(try parent(work, allowed: []) == nil)
        #expect(try parent(work, allowed: [Sample.absent]) == nil)
        #expect(try parent(excluded, allowed: [F.facet.id]) == nil)
        #expect(throws: Problem.self) { try parent(stale) }
        catalog.completionStates?[Sample.root] = .init(repeating: false, past: true, modified: nil)
        #expect(try parent(work) == nil)
    }
}
