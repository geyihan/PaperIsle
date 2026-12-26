import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ActionFixture {
    static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    static let facet = PlanFacet(id: "work", path: ["项目"])
    static let wait = PlanFacet(id: "wait", path: ["等回复"])
    static func item(_ name: String) -> PlanItem {
        PlanItem(title: name, origin: .omniFocus, project: facet, remoteID: name)
    }
    static func catalog(_ rows: [PlanItem], parents: [String: String] = [:]) -> OmniCatalog {
        var project = OmniCatalog.Project(id: facet.id, name: facet.name, folderID: nil, status: .active, sequential: false)
        project.addedAt = now
        project.revisionDate = now
        project.repeating = false
        project.completedByChildren = false
        let ids = rows.compactMap(\.remoteID)
        return OmniCatalog(folders: [], projects: [project, .init(id: "empty", name: facet.name, folderID: nil, status: .active)],
                           taskIDs: ids, parents: parents, tags: [wait], plannedDates: [:], displayOnly: [],
                           completionStates: Dictionary(uniqueKeysWithValues: ids.map {
                                ($0, .init(repeating: false, past: false, modified: 1_700_000_000_000))
                           }), taskMeta: Dictionary(uniqueKeysWithValues: ids.map { ($0, .init()) }),
                           tagMeta: [wait.id: .init(status: .onHold, allowsNextAction: false)])
    }
}

@Suite("项目分析快照")
struct ActionSnapshotTests {
    private typealias F = ActionFixture
    @Test func hierarchy() throws {
        let rows = ["group", "nested", "first", "second"].map(F.item)
        var catalog = F.catalog(rows, parents: ["nested": "group", "first": "nested", "second": "group"])
        catalog.taskMeta?["group"] = .init(sequential: true)
        catalog.taskMeta?["nested"]?.effectiveDeferDate = F.now.addingTimeInterval(60)
        let result = try ActionSnapshot(items: rows, catalog: catalog, now: F.now)
        #expect(result.projects[F.facet.id]?.total == 2)
        #expect(result.actions[rows[2].id]?.state == .deferred)
        #expect(result.actions[rows[3].id]?.state == .blocked)
        #expect(result.projects["empty"]?.total == 0)
        #expect(result.actions.count == 2)
        var prefs = PlanPreferences()
        prefs.workScope = .init(excludedProjects: [F.facet.id])
        let restricted = try ActionSnapshot(items: rows, catalog: catalog, preferences: prefs, now: F.now)
        #expect(restricted.actions.isEmpty && restricted.projects.count == 1)
    }

    @Test func waitingAndUnknown() throws {
        var row = F.item("task")
        row.tags = [F.wait]
        var catalog = F.catalog([row])
        var rules = ActionRules()
        func state() throws -> ActionState? {
            try ActionSnapshot(items: [row], catalog: catalog, rules: rules, now: F.now).actions[row.id]?.state
        }
        #expect(try state() == .blocked)
        rules.waitingTag = F.wait.id
        #expect(try state() == .waiting)
        catalog.taskMeta = nil
        #expect(try state() == .unknown)
        #expect(throws: Problem.self) { try ActionSnapshot(items: [row, row], catalog: catalog, now: F.now) }
    }

    @Test func localGroupsAndClosedProjects() throws {
        let group = PlanItem(title: "上级", project: F.facet)
        var child = PlanItem(title: "下级", project: F.facet)
        child.localParentID = group.id
        let first = PlanItem(title: "前置")
        let rows = [first, group, child]
        let edge = PlanDependency(predecessorID: first.id, successorID: group.id)
        let blocked = try ActionSnapshot(items: rows, catalog: nil, dependencies: [edge], now: F.now)
        #expect(blocked.actions[child.id]?.state == .blocked)
        var project = F.catalog([]).projects[0]
        for status in [OmniCatalog.ProjectStatus.onHold, .done, .dropped] {
            project.status = status
            let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: [], parents: [:])
            let snapshot = try ActionSnapshot(items: rows, catalog: catalog, now: F.now)
            #expect(snapshot.actions[child.id]?.state == .paused)
        }
    }

    @Test func missingTagsAndHistory() throws {
        var row = F.item("task")
        row.tags = [F.wait]
        var catalog = F.catalog([row])
        catalog.tagMeta = nil
        let unknown = try ActionSnapshot(items: [row], catalog: catalog, now: F.now)
        #expect(unknown.actions[row.id]?.state == .unknown)
        row.missing = true
        let snapshot = try ActionSnapshot(items: [row], catalog: F.catalog([]), now: F.now.addingTimeInterval(86_400 * 30))
        let project = try #require(snapshot.projects[F.facet.id])
        #expect(snapshot.health(project).contains(.insufficient))
        #expect(!snapshot.health(project).contains(.stalled))
    }

    @Test func capacityBoundary() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { F.item("id\($0)") }
        let local = (rows.count..<PlanPolicy.maxItems).map { PlanItem(title: "local\($0)") }
        let result = try ActionSnapshot(items: rows + local, catalog: F.catalog(rows), now: F.now)
        #expect(result.projects[F.facet.id]?.available.count == PlanPolicy.maxRemote)
        #expect(result.actions.count == PlanPolicy.maxItems)
    }
}
