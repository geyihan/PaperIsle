import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("OmniFocus 项目回顾")
struct ProjectReviewTests {
    typealias F = ActionFixture
    func sample() -> OmniCatalog.Project {
        var p = F.catalog([]).projects[0]
        p.reviewInterval = .init(steps: 1, unit: .weeks)
        p.nextReviewDate = F.now
        p.nativeReview = true
        return p
    }

    @Test func queueAndReadback() throws {
        var projects = [sample()]
        for (id, status) in [("held", OmniCatalog.ProjectStatus.onHold), ("done", .done), ("closed", .dropped)] {
            projects.append(.init(id: id, name: "项目", folderID: nil, status: status))
        }
        let catalog = OmniCatalog(folders: [], projects: projects, taskIDs: [], parents: [:])
        let result = try ActionSnapshot(items: [], catalog: catalog, now: F.now)
        #expect(result.reviewQueue().map(\.id) == ["work", "held"])
        #expect(result.reviewQueue(in: ["held"]).map(\.id) == ["held"])
        let change = try ProjectChange(sample(), kind: .mark)
        #expect(throws: Problem.self) { try change.verify(catalog, now: F.now) }
        projects[0].lastReviewDate = F.now
        projects[0].nextReviewDate = F.now.addingTimeInterval(86400)
        try change.verify(.init(folders: [], projects: projects, taskIDs: [], parents: [:]), now: F.now)
        #expect(throws: Problem.self) { try OmniSafety.check(sample(), catalog: catalog, scope: .init(excludedProjects: ["work"])) }
        projects[0].nativeReview = nil
        #expect(throws: Problem.self) { try ProjectChange(projects[0], kind: .mark) }
        #expect(throws: Problem.self) { try ProjectChange(sample(), kind: .interval, interval: .init(steps: 0, unit: .years)) }
    }

    @Test func movedBranchAndUnexpectedSchedule() throws {
        var project = OmniCatalog.Project(id: "project", name: "项目", folderID: "branch", status: .active)
        project.revisionDate = F.now
        project.nextReviewDate = F.now
        let root = OmniCatalog.Folder(id: "root", name: "目录", parentID: nil)
        let branch = OmniCatalog.Folder(id: "branch", name: "分组", parentID: root.id)
        let scope = PlanWorkScope(includedFolders: [root.id])
        func catalog(_ parent: OmniCatalog.Folder) -> OmniCatalog {
            .init(folders: [root, parent], projects: [project], taskIDs: [], parents: [:])
        }
        let path = try OmniSafety.ancestry(project.id, in: catalog(branch), scope: scope)
        #expect(path == [branch.id, root.id])
        let change = try ProjectChange(project, kind: .pause, folders: path)
        project.status = .onHold
        try change.verify(catalog(branch), now: F.now, scope: scope)
        let moved = OmniCatalog.Folder(id: branch.id, name: branch.name, parentID: nil)
        #expect(throws: Problem.self) { try change.verify(catalog(moved), now: F.now) }
        #expect(throws: Problem.self) { try OmniSafety.ancestry("project", in: catalog(moved), scope: scope) }
        project.nextReviewDate = nil
        #expect(throws: Problem.self) { try change.verify(catalog(branch), now: F.now) }
    }

    @Test(arguments: [ProjectChange.Kind.mark, .interval, .pause, .resume])
    func script(_ kind: ProjectChange.Kind) throws {
        var p = sample()
        if kind == .resume { p.status = .onHold }
        let change = try ProjectChange(p, kind: kind, interval: .init(steps: 2, unit: .months))
        let input = try OmniAutomation.Clock.encode(change)
        let js = #"""
        const Project = {Status:{Active:'active',OnHold:'onHold'}}
        Project.byIdentifier = id => ({id:{primaryKey:id},name:'项目',parentFolder:null,
            status:'\#(p.status?.rawValue ?? "")', modified:new Date(1778307200000),
            nextReviewDate:new Date(1778307200000),reviewInterval:{steps:1,unit:'weeks'},markReviewed(){} })
        """#
        let fake = js.replacingOccurrences(of: "1778307200000", with: String(Int64(F.now.timeIntervalSince1970 * 1000)))
        let source = ProjectChange.expression.replacingOccurrences(of: "const before", with: fake + "\nconst before")
        let reply = try OmniActionFixture.transport(source)(input)
        #expect(try JSONDecoder().decode([String:String].self, from: reply) == ["id":"work"])
        let moved = source.replacingOccurrences(of: "parentFolder:null", with: "parentFolder:{id:{primaryKey:'other'}}")
        #expect(try JSONDecoder().decode([String:Bool].self, from: OmniActionFixture.transport(moved)(input)) == ["rejected":true])
        let stale = source.replacingOccurrences(of: "name:'项目'", with: "name:'更名'")
        #expect(try JSONDecoder().decode([String:Bool].self, from: OmniActionFixture.transport(stale)(input)) == ["rejected":true])
    }
}
