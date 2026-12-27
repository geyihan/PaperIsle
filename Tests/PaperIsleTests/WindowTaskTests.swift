import Foundation
import Testing
@testable import PaperIsle

struct WindowTaskTests {
    private typealias F = ActionFixture
    private let id = "p"
    private func page(_ bytes: Data, _ items: [PlanItem], scope: PlanWorkScope = .init(),
                      customer: OmniCustomerScope? = nil) throws -> OmniWindowTasks {
        var catalog = F.catalog(items)
        catalog.perspectives = [.init(id: id, name: "检查")]
        catalog.capabilities = .init(perspectives: true)
        return try OmniWindowTasks(bytes, id: id, catalog: catalog, items: items, scope: scope, customer: customer)
    }

    @Test func projectionChecksRevisionLimitsAndScope() throws {
        let items = ["a","b"].map(F.item)
        let data = Data(#"["p",[["a",1700000000000],["b",1],["lost",null]]]"#.utf8)
        let result = try page(data, items)
        #expect(result.incomplete)
        #expect(result.rows.map(\.title) == ["a"])
        let hidden = try page(data, items, scope: .init(excludedProjects: [F.facet.id]))
        #expect(hidden.rows.isEmpty)
        #expect(throws: (any Error).self) { try page(data, items, customer: .init(folderID: "missing")) }
        for raw in [#"["q",[]]"#, #"["p",[["a",0],["a",0]]]"#, #"["p",[],false]"#,
                    #"["p",[["a",-1]]]"#, #"["p",[["a",0,1]]]"#, #"["p",[["a/b",0]]]"#, "null"] {
            #expect(throws: (any Error).self) { try page(Data(raw.utf8), items) }
        }
        let empty = try page(Data(#"["p",[]]"#.utf8), items)
        #expect(empty.rows.isEmpty && !empty.incomplete)
    }

    @Test func hostOrderDeduplicatesAndRejectsChangedWindows() throws {
        let setup = #"""
        const win = document.windows[0]
        win.perspective = {identifier:'p'}
        const node = key => ({object:Object.assign(new Task(),{id:{primaryKey:key}, modified:new Date(1700000000000)})})
        win.content = {rootNode:{apply:fn=>[node('b'),node('a'),node('b'),{object:new Project()}].forEach(fn)}}
        """#
        func load(_ end: String) throws -> OmniWindowTasks {
            let bytes = try WindowFixture.run(OmniWindowTasks.expression, windows: "[{}]",
                input: JSONEncoder().encode(id), setup: setup + "\n" + end)
            return try page(bytes, ["a","b"].map(F.item))
        }
        let result = try load("")
        #expect(result.rows.map(\.title) == ["b","a"])
        for change in ["document.windows.push({})", "win.perspective.identifier='other'",
                       "win.content.rootNode.apply=fn=>{fn(node('a'));win.perspective=null}"] {
            #expect(throws: (any Error).self) { try load(change) }
        }
    }

    @Test func maximumWindowSnapshot() throws {
        let names = (0..<PlanPolicy.maxRemote).map { "item_\($0)" }
        let data = try JSONSerialization.data(withJSONObject: [id, names.map { [$0,1_700_000_000_000] as [Any] }] as [Any])
        let result = try page(data, names.map(F.item))
        #expect(result.rows.count == names.count)
        #expect(!result.incomplete)
    }
}
