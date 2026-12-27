import Foundation
import Testing
import os
import IsleCore
@testable import PaperIsle

@Suite("看板标签绑定和独立确认")
struct TaskBoardTagTests {
    typealias Host = OmniActionFixture
    static let old = PlanFacet(id:"old",path:["原列"])
    static let selected = PlanFacet(id:"selected",path:["新列"])
    static let kept = PlanFacet(id:"kept",path:["无关"])
    static let wait = PlanFacet(id:"wait",path:["待回复"])
    static let group = PlanFacet(id:"group",path:["上级"])
    static let child = PlanFacet(id:"child",path:["上级","下级"])
    private static let reboundOnQueue = "reboundOnQueue"
    private enum AmbiguousReceipt {
        static let rejected = "duplicateRejection", accepted = "duplicateID"
        static let rejection = Data(#"{"rejected":true,"rejected":true}"#.utf8)
        static let success = Data(#"{"id":"item","id":"item"}"#.utf8)
    }

    static func data(after: Bool = false, missing: Bool = false, drift: String = "") throws -> Data {
        typealias Row = [String:Any]
        var source = try #require(JSONSerialization.jsonObject(with: CompleteAwaitTests.snapshot(0)) as? Row)
        let directory = [old,selected,kept,wait,group,child]
        func tag(_ facet: PlanFacet) -> Row { ["id":facet.id,"path":facet.path] }
        if drift == "projectSeries" {
            var projects = try #require(source["projects"] as? [Row])
            projects[0]["repeating"] = true
            source["projects"] = projects
        }
        source["tags"] = directory.map(tag)
        source["tagCount"] = directory.count
        source["mutuallyExclusiveTagIDs"] = [group.id]
        source["droppedTagIDs"] = [String]()
        source["tagMeta"] = Dictionary(uniqueKeysWithValues:directory.map {
            ($0.id,["status":$0.id == wait.id ? "onHold" : "active"])
        })
        source["capabilities"] = ["exclusive":true]
        var rows = try #require(source["items"] as? [Row])
        rows[0]["tags"] = ([after ? selected : old] + (missing ? [] : [kept,wait])).map(tag)
        if drift == "planned" || drift == "due" { rows[0][drift] = Host.revision + 1_000 }
        if drift == "flagged" || drift == "estimatedMinutes" {
            var meta = try #require(rows[0]["taskMeta"] as? Row)
            if drift == "flagged" { meta[drift] = true } else { meta[drift] = 30 }
            rows[0]["taskMeta"] = meta
        }
        source["items"] = rows
        return try JSONSerialization.data(withJSONObject:source)
    }

    @Test func rejectsReservedInactiveAndAmbiguousTags() async throws {
        var catalog = try await OmniPlanReader { try Self.data() }.readSnapshot().catalog
        let directory = TaskBoardTags(catalog:catalog)
        #expect(Set(directory.available.keys) == ["old","selected","kept"])
        var rules = ActionRules()
        rules.waitingTag = "kept"
        #expect(TaskBoardTags(catalog:catalog,rules:rules).available["kept"] == nil)
        var preferences = PlanPreferences()
        preferences.quadrantConfig = PlanQuadrantConfig(tagIDs:[.q1:"old"])
        var capacity = PlanCapacitySettings()
        capacity.milestoneTagID = "selected"
        preferences.capacitySettings = capacity
        #expect(TaskBoardTags(catalog:catalog,preferences:preferences).ordered.map(\.id) == ["kept"])
        catalog.droppedTagIDs = ["selected"]
        #expect(TaskBoardTags(catalog:catalog).available["selected"] == nil)
        catalog.mutuallyExclusiveTagIDs = []
        #expect(TaskBoardTags(catalog:catalog).available["child"]?.ancestors == ["group"])
        catalog.tags?.append(.init(id:"copy",path:Self.group.path))
        #expect(TaskBoardTags(catalog:catalog).available["child"] == nil)
        catalog.capabilities?.exclusive = nil
        #expect(TaskBoardTags(catalog:catalog).ordered.isEmpty)
    }

    @Test(arguments:["ok","foreign","exclusive","renamed","dropped","moved","otherTag","partial","newChild","series"])
    func boundedHostScript(scenario: String) async throws {
        let target = OmniTarget(id:"item",modified:Host.revision,project:"project",parent:nil,group:false)
        let command = TaskBoardTagCommand(target:target,folders:[],before:["old","kept"],
            chosen:.init(tag:Self.selected,ancestors:[]),removed:[.init(tag:Self.old,ancestors:[])])
        let setup = #"""
        const Project = {Status:{Active:"active"}}, Tag = {Status:{Active:"active"}}
        const project = {id:{primaryKey:"project"},status:"active",parentFolder:null,repetitionRule:null}
        const task = lookup('item')
        task.containingProject = project
        const makeTag = (id,name) => ({id:{primaryKey:id},name,status:"active",parent:null,childrenAreMutuallyExclusive:false})
        const a = makeTag("old","原列"), b = makeTag("selected","新列"), c = makeTag("kept","无关")
        const flattenedTags = [a,b,c]
        task.tags = [a,c]
        task.addTags = tags => {task.tags.push(...tags)}
        task.removeTags = tags => {task.tags=task.tags.filter(t => !tags.includes(t))}
        """#
        let mutation: String
        switch scenario {
        case "series": mutation = "project.repetitionRule = {}"
        case "foreign": mutation = "task.modified = new Date(0)"
        case "exclusive": mutation = "b.childrenAreMutuallyExclusive = true"
        case "renamed": mutation = "a.name = 'other'"
        case "dropped": mutation = "b.status = 'dropped'"
        case "moved": mutation = "project.parentFolder = {id:{primaryKey:'out'},parent:null}"
        case "otherTag": mutation = "task.tags = [a]"
        case "partial": mutation = "task.addTags = () => {}"
        case "newChild": mutation = "c.parent = b"
        default: mutation = ""
        }
        let marker = "const r = request.target"
        let js = TaskBoardTagCommand.expression.replacingOccurrences(of:marker,with:setup + "\n" + mutation + "\n" + marker)
        let transport = Host.transport(js)
        if scenario == "partial" {
            await #expect(throws: Problem.self) { try await command.send(transport) }
        } else {
            #expect(try await command.send(transport) == (scenario == "ok"))
        }
    }

    @MainActor @Test(arguments:["ok","revoked","newBoard","diskRevoked","projectSeries","badReceipt","mismatch","rejected","timeout","disabled",
                                "planned","due","flagged","estimatedMinutes", AmbiguousReceipt.rejected, AmbiguousReceipt.accepted,
                                TaskBoardTagTests.reboundOnQueue])
    func verifiedOnly(scenario: String) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home), settings = ActionPreferences(home:home)
        let reader = OmniPlanReader { try Self.data() }
        try store.mergeSnapshot(try await reader.readSnapshot(),links:[])
        let sync = OmniRefreshController(checkpoint:.init(home:home)) { _ in throw PlanPolicy.invalid }
        sync.configure(Host.enabled,foreground:true,blocked:true)
        let item = try #require(store.items.first)
        let archive = TaskBoardArchive(home:home)
        let initial = try archive.read()
        var state = initial.state
        state.columns[0].tag = "selected"
        state.columns[1].tag = "old"
        let version = store.generation
        let snapshot = try archive.save(state,replacing:initial,store:store,version:version)
        let scope = try TaskBoardScope(items:store.items,catalog:store.catalog,version:version,enabled:true,now:Date())
        let board = try TaskBoardProjection(scope:scope,state:snapshot.state)
        if scenario == "ok" {
            let previous = try TaskBoardProjection(scope:scope,state:initial.state)
            #expect(throws: Problem.self) {
                try TaskBoardTagPlan(item:item,lane:.queue,projection:previous,snapshot:snapshot,version:version,
                                     store:store,settings:settings,permit:sync.permit)
            }
            #expect(throws: Problem.self) {
                try board.checkBinding(item.reviewIdentity,lane:.queue,snapshot:snapshot,version:UUID())
            }
        }
        let plan = try TaskBoardTagPlan(item:item,lane:.queue,projection:board,snapshot:snapshot,version:version,
                                        store:store,settings:settings,permit:sync.permit)
        #expect(plan.command.after == ["selected","kept","wait"])
        let calls = OSAllocatedUnfairLock(initialState:0)
        if scenario == "revoked" { sync.permit.invalidate() }
        if scenario == "newBoard" {
            _ = try archive.save(snapshot.state,replacing:snapshot,store:store,version:version)
        }
        func apply() async throws {
            try await plan.submit(store:store,settings:settings,sync:sync,
                preferences:{ scenario == "disabled" ? ExtensionPreferences() : Host.enabled },
                reader:OmniPlanReader { try Self.data(after:true,missing:scenario == "mismatch",drift:scenario) },
                checkAccess:{ if scenario == "diskRevoked" { throw OmniSafety.stale } },
                transport:{ data in
                    calls.withLock { $0 += 1 }
                    let text = String(decoding:data,as:UTF8.self)
                    guard !text.contains("测试"), !text.contains("无关"), !text.contains("待回复") else { throw PlanPolicy.invalid }
                    if scenario == "timeout" { throw CancellationError() }
                    if scenario == "rejected" { return Data(#"{"rejected":true}"#.utf8) }
                    if scenario == AmbiguousReceipt.rejected { return AmbiguousReceipt.rejection }
                    if scenario == AmbiguousReceipt.accepted { return AmbiguousReceipt.success }
                    if scenario == "badReceipt" { return Data(#"{"id":"wrong"}"#.utf8) }
                    return Data(#"{"id":"item"}"#.utf8)
                },links:{ [] })
        }
        if scenario == Self.reboundOnQueue {
            var rebound = snapshot.state
            let lane = try #require(rebound.columns.firstIndex(where: { $0.id == .queue }))
            rebound.columns[lane].tag = Self.kept.id
            let file = try LocalArchiveFile<TaskBoardPolicy>(home: home)
            let original = try #require(try file.read())
            let peer = try archive.save(rebound, replacing: snapshot, store: store, version: version)
            let replacement = try #require(try file.read())
            try file.publish(original, replacing: replacement)
            await #expect(throws: TaskNotCreated.self) {
                try await OmniAutomation.checkingBeforeDispatch({
                    try LocalArchiveFile<TaskBoardPolicy>(home: home).publish(replacement, replacing: original)
                }) {
                    try await apply()
                }
            }
            #expect(try archive.read().state == peer.state)
            #expect(store.generation == version && store.items.first == item && !sync.requiresRefresh)
            #expect(try OmniWriteCheckpoint(home: home).pending() == nil)
            #expect(calls.withLock { $0 } == .zero)
            return
        }
        if scenario == "ok" {
            try await apply()
            #expect(store.generation != version)
            #expect(Set(store.items.first?.tags.map(\.id) ?? []) == plan.command.after)
            #expect(!sync.requiresRefresh)
        } else {
            await #expect(throws: Problem.self) { try await apply() }
            let uncertain = ["projectSeries","mismatch","timeout","badReceipt","planned","due","flagged","estimatedMinutes",
                             AmbiguousReceipt.rejected, AmbiguousReceipt.accepted].contains(scenario)
            #expect(sync.requiresRefresh == uncertain)
            let pending = try OmniWriteCheckpoint(home: home).pending()
            #expect((pending != nil) == uncertain)
            if uncertain { await #expect(throws: Problem.self) { try await apply() } }
            #expect(store.generation == version && store.items.first == item)
        }
        #expect(calls.withLock { $0 } == (["revoked","diskRevoked","newBoard","disabled"].contains(scenario) ? 0 : 1))
    }
}
