import Foundation
import Testing
@testable import PaperIsle

struct WindowFocusTests {
    private typealias Focus = OmniWindowFocus
    private let catalog = ActionFixture.catalog([])
    private let project = ActionFixture.facet.id

    @Test func navigationIsScopedAndPreservesVisibility() throws {
        let route = try #require(OmniCompanionRoute(projectID: project))
        let request = OmniCompanionRequest(route: route, version: UUID())
        let target = try CompanionNavigation(request: request, catalog: catalog, scope: .init(), gantt: true, visibility: .init())
        #expect(target.project == project && target.gantt)
        #expect(throws: (any Error).self) {
            try CompanionNavigation(request: request, catalog: catalog, scope: .init(), gantt: true,
                                    visibility: .init(hidden: [project]))
        }
        let restricted = PlanWorkScope(excludedProjects: [project])
        #expect(throws: (any Error).self) {
            try CompanionNavigation(request: request, catalog: catalog, scope: restricted, gantt: false, visibility: .init())
        }
        #expect(throws: (any Error).self) { try Focus.Target(.project(project), catalog: catalog, scope: restricted) }
        #expect(throws: (any Error).self) { try Focus.Target(.inbox, catalog: catalog, scope: .init()) }
    }

    @Test func customerFocusRejectsExcludedDescendantsAndDuplicateTargets() throws {
        let catalog = OmniCatalog(folders: [.init(id: "f", name: "公开", parentID: nil),
                                           .init(id: "g", name: "内部", parentID: "f")],
                                  projects: [.init(id: "p", name: "任务", folderID: "g", status: .active)],
                                  taskIDs: [], parents: [:])
        let folder = try Focus.Target(.folder("f"), catalog: catalog, scope: .init())
        let item = try Focus.Target(.project("p"), catalog: catalog, scope: .init())
        #expect(item.parents == ["g","f"])
        #expect(throws: (any Error).self) {
            try Focus.Target(.folder("f"), catalog: catalog, scope: .init(excludedFolders: ["g"]))
        }
        #expect(throws: (any Error).self) {
            try Focus.Target(.folder("f"), catalog: catalog, scope: .init(includedFolders: ["g"]))
        }
        let empty = OmniCatalog(folders: catalog.folders, projects: [], taskIDs: [], parents: [:])
        #expect(throws: (any Error).self) {
            try Focus.Target(.folder("f"), catalog: empty, scope: .init(excludedFolders: ["g"]))
        }
        let repeated = Focus.State(window: 1, focus: [folder,folder])
        #expect(throws: (any Error).self) { try repeated.validate(in: catalog, scope: .init()) }
    }

    private func run(_ request: Focus.Request, setup: String = "", window: Int = 5,
                     directory: OmniCatalog? = nil) throws -> Focus.State {
        let fake = #"""
        function Stub() {
            return {defaultDocument:{documentWindows:()=>[{id:()=>\#(window)}]},evaluateJavascript:program=>{
                class Project {}
                class Folder {}
                const document = {windows:[{focus:null}]}
                const item = Object.assign(new Project(),{id:{primaryKey:"work"},parentFolder:null})
                Project.byIdentifier=id=>id==="work"?item:null
                \#(setup)
                return Function('document','Project','Folder','return '+program)(document,Project,Folder)
            }}
        }
        """#
        let script = fake + "\n" + Focus.program.replacingOccurrences(of: "Application(", with: "Stub(")
        guard !script.contains("Application(") else { throw PlanPolicy.invalid }
        let data = try OmniFocusScript.run(JSONEncoder().encode(request), source: script)
        let result = try JSONDecoder().decode(Focus.State.self, from: data)
        try result.validate(in: directory ?? catalog, scope: .init())
        return result
    }

    @Test func focusRejectsAnExcludedProjectMovedAfterSync() throws {
        let branch = OmniCatalog(folders: [.init(id: "f", name: "目录", parentID: nil)], projects: [],
                                 taskIDs: [], parents: [:])
        let scope = PlanWorkScope(excludedProjects: ["work"])
        let target = try Focus.Target(.folder("f"), catalog: branch, scope: scope)
        let request = Focus.Request(before: .init(window: 5, focus: []), desired: [target], scope: scope)
        let setup = """
        const folder = Object.assign(new Folder(), {id:{primaryKey:'f'},parent:null,children:[]})
        Folder.byIdentifier = id => id === 'f' ? folder : null
        """
        #expect(try run(request, setup: setup, directory: branch).focus == [target])
        #expect(throws: (any Error).self) {
            try run(request, setup: setup + ";folder.children.push(item)", directory: branch)
        }
    }

    @Test func focusAndConditionalRestoration() throws {
        let old = try run(.init(before: nil, desired: nil))
        let target = try Focus.Target(.project(project), catalog: catalog, scope: .init())
        let apply = Focus.Request(before: old, desired: [target])
        let applied = try run(apply)
        #expect(applied.focus == [target])
        let restore = Focus.Request(before: applied, desired: old.focus)
        let focused = "document.windows[0].focus=[item]"
        let strictSetter = """
        let scope = [item]
        Object.defineProperty(document.windows[0], "focus", {
            get: () => scope.length ? scope : null,
            set: value => { if (!Array.isArray(value)) throw Error(); scope = value }
        })
        """
        let restored = try run(restore, setup: strictSetter)
        #expect(restored == old)
        #expect(throws: (any Error).self) { try run(restore) }
        #expect(throws: (any Error).self) { try run(apply, window: 6) }
        for setup in [focused, "item.parentFolder={id:{primaryKey:'new'}}", "document.windows.push({})",
                      "Object.freeze(document.windows[0])", "Project.byIdentifier=()=>null"] {
            #expect(throws: (any Error).self) { try run(apply, setup: setup) }
        }
    }
}
