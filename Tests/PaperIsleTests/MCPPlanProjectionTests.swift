import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("计划授权范围与最小复盘")
struct MCPPlanProjectionTests {
    private typealias F = ActionFixture
    private typealias Projection = MCPPlanProjection

    @Test func hierarchyAndIsolation() throws {
        var rows = ["parent", "nested", "first", "last", "abandoned", "earlier", "hidden"].map(F.item)
        rows[2].note = "私人备注"
        rows[2].actualMinutes = 777
        rows[2].title = "可见动作"
        rows[3].status = .done
        rows[3].completed = F.now
        rows[4].status = .cancelled
        rows[6].project = .init(id: "empty", path: F.facet.path)
        var catalog = F.catalog(rows, parents: ["nested": "parent", "first": "nested", "last": "parent"])
        catalog.completionStates?["earlier"] = .init(repeating: false, past: true, modified: nil)
        var missing = F.item("missing")
        missing.missing = true
        let items = rows + [missing, PlanItem(title: "本机数据")]
        let view = try Projection(items: items, catalog: catalog, work: .init(), customer: nil, enabled: true)
        let both = try view.export(projects: [F.facet.id], capabilities: [.review, .tasks])
        #expect(both.tasks.map(\.title) == ["可见动作", "last"])
        #expect(both.projects.first?.summary == .init(open: 1, completed: 1))
        #expect(both.tasks.allSatisfy { $0.project == both.projects.first?.id })
        let encoded = try JSONEncoder().encode(both)
        for text in ["私人备注", "first", "parent", "hidden", "earlier", "abandoned", "本机数据", "actualMinutes"] {
            #expect(encoded.range(of: Data(text.utf8)) == nil)
        }
        let summary = try view.export(projects: [F.facet.id], capabilities: [.review])
        #expect(summary.tasks.isEmpty)
        #expect(summary.projects.first?.summary == both.projects.first?.summary)
        #expect(summary.projects.first?.id != both.projects.first?.id)
        let tasks = try view.export(projects: [F.facet.id], capabilities: [.tasks])
        #expect(tasks.projects.first?.summary == nil)
        #expect(tasks.tasks.first?.id != both.tasks.first?.id)
        let proposal = try view.export(projects: [F.facet.id], capabilities: [.proposals])
        #expect(proposal.projects.first?.summary == nil && proposal.tasks.isEmpty)
    }

    @Test func workAndCustomerIntersection() throws {
        var rows = ["shown", "other"].map(F.item)
        let folder = OmniCatalog.Folder(id: "folder", name: "不可传出的上级", parentID: nil)
        let project = OmniCatalog.Project(id: F.facet.id, name: F.facet.name, folderID: folder.id, status: .active)
        for i in rows.indices {
            rows[i].project = .init(id: project.id, path: [folder.name, project.name])
        }
        rows[0].tags = [F.wait]
        let original = F.catalog(rows)
        let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: original.taskIDs,
                                  parents: [:], tags: original.tags, plannedDates: [:], displayOnly: [],
                                  completionStates: original.completionStates)
        let customer = OmniCustomerScope(folderID: folder.id, tagID: F.wait.id)
        let view = try Projection(items: rows, catalog: catalog, work: .init(), customer: customer, enabled: true)
        let export = try view.export(projects: [project.id], capabilities: [.tasks, .review])
        #expect(export.tasks.map(\.title) == ["shown"])
        #expect(export.projects.first?.summary == .init(open: 1, completed: 0))
        #expect(try JSONEncoder().encode(export).range(of: Data(folder.name.utf8)) == nil)
        var work = PlanWorkScope()
        work.excludedProjects = [project.id]
        #expect(throws: Problem.self) {
            try Projection(items: rows, catalog: catalog, work: work, customer: customer, enabled: true)
                .export(projects: [project.id], capabilities: [.review])
        }
    }

    @Test func invalidInput() throws {
        let rows = [F.item("item")]
        let catalog = F.catalog(rows)
        #expect(throws: Problem.self) {
            try Projection(items: rows, catalog: catalog, work: .init(), customer: nil, enabled: false)
        }
        let view = try Projection(items: rows, catalog: catalog, work: .init(), customer: nil, enabled: true)
        for scope in [[], ["unknown"], [F.facet.id, F.facet.id]] {
            #expect(throws: Problem.self) { try view.export(projects: scope, capabilities: [.tasks]) }
        }
        #expect(throws: Problem.self) { try view.export(projects: [F.facet.id], capabilities: []) }
        #expect(throws: Problem.self) { try view.export(projects: [F.facet.id], capabilities: [.tasks, .tasks]) }
    }

    @Test func excludedBranches() throws {
        var rows = ["inactive", "old", "dropped", "child", "other", "deleted", "leaf"].map(F.item)
        rows[0].status = .cancelled
        var catalog = F.catalog(rows, parents: ["child": "inactive", "other": "old", "deleted": "dropped"])
        catalog.completionStates?["old"] = .init(repeating: true, past: true, modified: nil)
        catalog.taskMeta?["dropped"] = .init(availability: .dropped)
        let view = try Projection(items: rows, catalog: catalog, work: .init(), customer: nil, enabled: true)
        let filtered = try view.export(projects: [F.facet.id], capabilities: [.tasks, .review])
        #expect(filtered.tasks.map(\.title) == ["leaf"])
        #expect(filtered.projects.first?.summary == .init(open: 1, completed: 0))
        let closed = OmniCatalog(folders: [], projects: [
            .init(id: F.facet.id, name: F.facet.name, folderID: nil, status: .onHold)
        ], taskIDs: catalog.taskIDs, parents: catalog.parents, tags: catalog.tags,
           plannedDates: [:], displayOnly: [], completionStates: catalog.completionStates)
        let disabled = try Projection(items: rows, catalog: closed, work: .init(), customer: nil, enabled: true)
        #expect(disabled.options.isEmpty)
        #expect(throws: Problem.self) {
            try disabled.export(projects: [F.facet.id], capabilities: [.tasks])
        }
    }

    @Test func fullCapacity() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { F.item("t\($0)") }
        let view = try Projection(items: rows, catalog: F.catalog(rows), work: .init(), customer: nil, enabled: true)
        let summary = try view.export(projects: [F.facet.id], capabilities: [.review])
        #expect(summary.projects.first?.summary?.open == rows.count)
        #expect(summary.tasks.isEmpty)
    }
}
