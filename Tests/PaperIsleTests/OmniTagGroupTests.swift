import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("四象限标签组独立授权与核对")
struct OmniTagGroupTests {
    private let names = ["A", "B", "C", "D"]
    private let root = PlanFacet(id: "root", path: ["Group"])
    private let first = PlanFacet(id: "t1", path: ["Group", "A"])
    private func catalog(_ tags: [PlanFacet] = []) -> OmniCatalog {
        OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:], tags: tags,
                    plannedDates: [:], displayOnly: [], mutuallyExclusiveTagIDs: [], droppedTagIDs: [])
    }
    private func proposal(_ catalog: OmniCatalog, _ version: UUID = UUID()) throws -> OmniTagPlan {
        try OmniTagPlan(parent: "Group", names: names, exclusive: true, version: version, catalog: catalog)
    }

    @Test func reuseDropDuplicatesCapacityAndSharedGroups() throws {
        let partial = catalog([root, first])
        let plan = try proposal(partial)
        #expect(plan.additions == 3 && plan.enableExclusive)
        let shared = catalog([root, first, PlanFacet(id: "other", path: ["Group", "Other"])])
        #expect(try !proposal(shared).enableExclusive)
        var blocked = partial
        blocked.droppedTagIDs = [first.id]
        #expect(throws: (any Error).self) { try proposal(blocked) }
        blocked.droppedTagIDs = [root.id]
        #expect(throws: (any Error).self) { try proposal(blocked) }
        blocked.droppedTagIDs = nil
        #expect(throws: (any Error).self) { try proposal(blocked) }
        let duplicate = catalog([root, PlanFacet(id: "other", path: ["group"])])
        #expect(throws: (any Error).self) { try proposal(duplicate) }
        for invalid in [["A", "B", "C", "a"], ["", "B", "C", "D"], ["A", "B", "C", "D\n"], ["A"]] {
            #expect(throws: (any Error).self) {
                try OmniTagPlan(parent: "Group", names: invalid, exclusive: false, version: UUID(), catalog: partial)
            }
        }
        let full = catalog((0..<OmniCatalog.maxTags).map { PlanFacet(id: "id\($0)", path: ["n\($0)"]) })
        #expect(throws: (any Error).self) { try proposal(full) }
    }

    /// Runs the static automation expression against memory-only directory objects.
    private func mock(_ setup: String = "") -> OmniTaskWriter.Transport {
        let code = #"""
        function Sandbox(bundle) {
            return {
                defaultDocument:{id:()=>'test'},
                evaluateJavascript:expression=>{
                    const all = []
                    function Tag(name, parent) {
                        this.parent = parent
                        this.name = name
                        this.id = {primaryKey: parent ? 't'+all.length : 'root'}
                        this.ending = this
                        this.status = 'active'
                        this.childrenAreMutuallyExclusive = false
                        all.push(this)
                    }
                    Tag.Status = {Dropped:'dropped'}
                    \#(setup)
                    return Function('flattenedTags','Tag','return ' + expression)(all, Tag)
                }
            }
        }
        """# + "\n" + OmniTagWriteScript.source.replacingOccurrences(of: "Application(", with: "Sandbox(")
        return { data in
            guard !code.contains("Application(") else { throw TaskNotCreated("测试禁止外部写入") }
            return try OmniFocusScript.run(data, source: code)
        }
    }

    @Test func realInterpreterSimulatesIncrementalAndReadOnlyProperty() async throws {
        let partial = try proposal(catalog([root, first]))
        let fixture = "const group = new Tag('Group',null); new Tag('A',group)"
        let verified = try await OmniTagWriteScript.send(partial, transport: mock(fixture))
        #expect(verified.parentID == root.id)
        #expect(verified.childIDs == ["t1", "t2", "t3", "t4"])
        #expect(verified.mutuallyExclusiveApplied)
        let readOnly = fixture + "; Object.defineProperty(group,'childrenAreMutuallyExclusive',{get:()=>false,set:()=>{throw Error()}})"
        let fallback = try await OmniTagWriteScript.send(partial, transport: mock(readOnly))
        #expect(!fallback.mutuallyExclusiveApplied && fallback.childIDs == verified.childIDs)
        let dropped = fixture + "; all[1].status='dropped'"
        await #expect(throws: TaskNotCreated.self) {
            try await OmniTagWriteScript.send(partial, transport: mock(dropped))
        }
        await #expect(throws: TaskNotCreated.self) {
            try await OmniTagWriteScript.send(partial, transport: mock(fixture + "; new Tag('B',group)"))
        }
    }

    private var verifiedData: Data {
        Data(#"""
        {"folders":[],"folderCount":0,"projects":[],"projectCount":0,"tagCount":5,"items":[],"count":0,
        "tags":[{"id":"root","path":["Group"]},{"id":"t1","path":["Group","A"]},
        {"id":"t2","path":["Group","B"]},{"id":"t3","path":["Group","C"]},{"id":"t4","path":["Group","D"]}],
        "mutuallyExclusiveTagIDs":["root"],"droppedTagIDs":[]}
        """#.utf8)
    }

    @Test(arguments: [
        #"{"failure":"permission","failure":"stale"}"#,
        #"{"failure":"permission","parentID":null}"#,
        #"{"parentID":"root","parentID":"root","childIDs":["t1","t2","t3","t4"],"mutuallyExclusiveApplied":true}"#,
        #"{"parentID":"root","childIDs":["t1","t1","t3","t4"],"mutuallyExclusiveApplied":true}"#,
        #"{"parentID":"root","childIDs":["t1","root","t3","t4"],"mutuallyExclusiveApplied":true}"#,
        #"{"parentID":"root","childIDs":["t1","t2","t3","t4"],"mutuallyExclusiveApplied":true,"unknown":false}"#
    ])
    func ambiguousTagReceiptsRequireVerification(_ reply: String) async throws {
        let plan = try proposal(catalog())
        await #expect(throws: Problem.self) {
            try await OmniTagWriteScript.send(plan, transport: { _ in Data(reply.utf8) })
        }
    }

    @MainActor @Test func confirmedCreationAndUncertainResultsRequireRecovery() async throws {
        let fs = FileManager.default
        for scenario in ["success", "partial", "mismatch", "permission", "disabled", "unreadable"] {
            let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try fs.createDirectory(at: home, withIntermediateDirectories: false)
            defer { try? fs.removeItem(at: home) }
            let store = PlanStore(home: home)
            try store.mergeSnapshot(.init(items: [], catalog: catalog()), links: [])
            let plan = try proposal(try #require(store.catalog), store.generation)
            var enabled = ExtensionPreferences()
            enabled.set(.omniFocus, enabled: scenario != "disabled")
            let checkpoint = OmniWriteCheckpoint(home: home)
            let sync = OmniRefreshController(checkpoint: checkpoint) { _ in throw PlanPolicy.invalid }
            sync.configure(enabled, foreground: true, blocked: true)
            defer { sync.stop() }
            let reply = verifiedData
            let reader = OmniPlanReader { scenario == "unreadable" ? Data() : reply }
            let transport: OmniTaskWriter.Transport
            switch scenario {
            case "disabled": transport = { _ in Issue.record("未授权请求发出"); return Data() }
            case "partial": transport = mock("all.push = function(t){if (this.length>1) throw Error(); return Array.prototype.push.call(this,t)}")
            case "permission": transport = { _ in Data(#"{"failure":"permission"}"#.utf8) }
            case "mismatch": transport = { _ in Data(#"{"parentID":"other","childIDs":["t1","t2","t3","t4"],"mutuallyExclusiveApplied":true}"#.utf8) }
            default: transport = mock()
            }
            do {
                let applied = try await OmniTagWriteback.apply(plan, store: store, sync: sync, preferences: { enabled },
                    reader: reader, transport: transport, links: { [] })
                #expect(scenario == "success" && applied)
                #expect(store.preferences.quadrantConfig?.tagIDs[.q4] == "t4")
                #expect(!sync.requiresRefresh)
                #expect(try checkpoint.pending() == nil)
            } catch {
                #expect(scenario != "success")
                #expect(store.preferences.quadrantConfig == nil)
                let uncertain = ["partial", "unreadable", "mismatch"].contains(scenario)
                #expect(sync.requiresRefresh == uncertain)
                #expect(try (checkpoint.pending() != nil) == uncertain)
                if uncertain {
                    #expect(throws: (any Error).self) { try sync.beginWrite(.editor) }
                    let reopened = OmniRefreshController(checkpoint: checkpoint) { _ in throw PlanPolicy.invalid }
                    reopened.configure(enabled, foreground: true, blocked: false)
                    #expect(reopened.requiresRefresh)
                    reopened.stop()
                }
            }
        }
    }
}
