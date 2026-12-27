import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct CompanionSelectionTests {
    typealias Route = OmniCompanionRoute

    @Test func navigationIntentsOnlyAcceptCanonicalIdentifiers() throws {
        for endpoint in ["folder", "perspective", "workbench", "task-note", "project-note", "focus-preview", "gantt"] {
            let raw = "paperisle://omnifocus/\(endpoint)/Ab_c1"
            let link = try #require(URL(string: raw))
            let parsed = try #require(Route(link))
            #expect(parsed.address == raw)
            for bad in ["?write=1", "#done", "/", ",b", ".1", "%61"] {
                let invalid = try #require(URL(string: raw + bad))
                #expect(Route(invalid) == nil)
            }
        }
        let catalog = ActionFixture.catalog([])
        let version = UUID()
        for route in [Route(folderID: "missing"), Route(perspectiveID: "missing")] {
            let request = OmniCompanionRequest(route: try #require(route), version: version)
            #expect(throws: (any Error).self) {
                try request.selection(enabled: true, version: version, items: [], catalog: catalog, preferences: .init())
            }
        }
    }

    @Test func canonicalSelectionAndProjectRoundTrip() throws {
        let ids = (0..<Route.maxSelection).map {
            let suffix = String($0)
            return String(repeating: "A", count: TaskLinkPolicy.maxID - suffix.count) + suffix
        }
        let many = try #require(Route(taskIDs: ids))
        #expect(many.address.utf8.count == Route.maxBytes)
        #expect(many.taskID == nil)
        #expect(Route(taskIDs: ["a"]) == Route(taskID: "a"))
        let project = try #require(Route(projectID: "Ab-c_9"))
        #expect(project.address == "paperisle://omnifocus/project/Ab-c_9")
        for route in [many, project, try #require(Route(taskIDs: ["a", "A"]))] {
            let url = try #require(URL(string: route.address))
            #expect(ReadingDestination(url) == .companion(route))
            #expect(TaskBacklink.parse(url) == nil && Desktop.destination(url) == nil)
        }
        #expect(Route(taskIDs: ids + ["last"]) == nil)
    }

    @Test func noAmbiguousCommandsOrSilentTruncation() throws {
        #expect(Route(taskIDs: []) == nil)
        for suffix in ["", "a", "a,", ",b", "a,,b", "x,x", "a,%41", "a,b.1", "a,b/complete",
                       "a,b?x-success=url", "a,b#write", "a,b%2Cc", "a,b/c", "a,b%00"] {
            let url = try #require(URL(string: Route.selectionPrefix + suffix))
            #expect(ReadingDestination(url) == nil)
        }
        for suffix in ["", "a,b", "x/", "a.b", "a?b", "a#b", "x%2Fy", "x%41", "../a"] {
            let url = try #require(URL(string: Route.projectPrefix + suffix))
            #expect(ReadingDestination(url) == nil)
        }
    }
}

extension CompanionSelectionTests {
    private typealias F = ActionFixture

    @Test func maximumProjectAndReversedSelectionUseTheSameCatalog() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { F.item("ID_\($0)") }
        var directory = F.catalog(rows)
        let snapshot = UUID()
        func preview(_ route: Route) throws -> OmniCompanionRequest.Selection {
            try OmniCompanionRequest(route: route, version: snapshot)
                .selection(enabled: true, version: snapshot, items: rows, catalog: directory, preferences: .init())
        }
        let last = Array(directory.taskIDs.suffix(Route.maxSelection).reversed())
        let project = try #require(Route(projectID: F.facet.id))
        let selection = try #require(Route(taskIDs: last))
        let result = try preview(project)
        #expect(result.rows.map(\.title) == directory.taskIDs)
        #expect(result.row(rows.last?.id)?.title == directory.taskIDs.last)
        #expect(result.row(UUID()) == nil && result.row(nil) == nil)
        #expect(try preview(selection).rows.map(\.title) == last)
        directory.completionStates = nil
        #expect(throws: Problem.self) { try preview(project) }
        #expect(throws: Problem.self) { try preview(selection) }
    }

    private func droppingFirst(_ snapshot: OmniCatalog) -> OmniCatalog {
        var projects = snapshot.projects
        projects[0].status = .dropped
        return OmniCatalog(folders: snapshot.folders, projects: projects, taskIDs: snapshot.taskIDs,
                           parents: snapshot.parents, tags: snapshot.tags, plannedDates: snapshot.plannedDates,
                           displayOnly: snapshot.displayOnly, completionStates: snapshot.completionStates)
    }

    @Test func orderedAtomicAndScoped() throws {
        var rows = ["root", "child", "other"].map(F.item)
        let snapshot = UUID()
        let request = OmniCompanionRequest(route: try #require(Route(taskIDs: ["child", "root"])), version: snapshot)
        var directory = F.catalog(rows, parents: ["child": "root"])
        var prefs = PlanPreferences()
        func load() throws -> OmniCompanionRequest.Selection {
            try request.selection(enabled: true, version: snapshot, items: rows, catalog: directory, preferences: prefs)
        }
        #expect(try load().rows.map(\.title) == ["child", "root"])
        #expect(throws: Problem.self) {
            try request.resolve(enabled: true, version: snapshot, items: rows, catalog: directory, preferences: prefs)
        }
        prefs.workScope = .init(excludedProjects: [F.facet.id])
        #expect(throws: Problem.self) { try load() }
        prefs = .init()
        directory = droppingFirst(directory)
        #expect(throws: Problem.self) { try load() }
        directory = F.catalog(rows, parents: ["child": "root"])
        directory.completionStates?["child"] = .init(repeating: false, past: true, modified: nil)
        #expect(throws: Problem.self) { try load() }
        rows.remove(at: 1)
        directory = F.catalog(rows)
        #expect(throws: Problem.self) { try load() }
    }

    @Test func projectUsesIdentityNotDisplayNameAndExcludesHistory() throws {
        let rows = ["root", "child", "older"].map(F.item)
        let snapshot = UUID()
        var directory = F.catalog(rows, parents: ["child": "root"])
        directory.completionStates?["older"] = .init(repeating: false, past: true, modified: nil)
        var prefs = PlanPreferences()
        func load(_ id: String) throws -> OmniCompanionRequest.Selection {
            let request = OmniCompanionRequest(route: try #require(Route(projectID: id)), version: snapshot)
            return try request.selection(enabled: true, version: snapshot, items: rows.reversed(),
                                         catalog: directory, preferences: prefs)
        }
        let project = try load(F.facet.id)
        #expect(project.project == F.facet)
        #expect(project.rows.map(\.title) == ["root", "child"])
        #expect(try load("empty").rows.isEmpty)
        #expect(throws: Problem.self) { try load("gone") }
        prefs.workScope = .init(excludedProjects: [F.facet.id])
        #expect(throws: Problem.self) { try load(F.facet.id) }
        prefs = .init()
        directory = droppingFirst(directory)
        #expect(throws: Problem.self) { try load(F.facet.id) }
    }
}
