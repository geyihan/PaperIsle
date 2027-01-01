import Foundation
import Testing
import os
import IsleCore
@testable import PaperIsle

enum OmniActionFixture {
    static let revision: Int64 = 1_800_000_000_000
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let row = #"""
    {"id":"item","title":"测试","status":"open","project":null,"tags":[],
     "planned":1800000000000,"due":null,"completed":null,"parentID":null,"displayOnly":false,
     "completionState":{"repeating":false,"past":false,"modified":1800000000000},
     "taskMeta":{"flagged":false,"sequential":false,"availability":"available","completedByChildren":false}}
    """#
    static let second = row.replacingOccurrences(of: "item", with: "second")

    enum ReadbackRevision: CaseIterable, Sendable {
        case older, missing, same, newer

        var accepted: Bool { self == .same || self == .newer }

        func applying(to row: String) -> String {
            let baseline = OmniActionFixture.revision
            let step = Int64(OmniWritePolicy.one)
            let value: String
            switch self {
            case .older: value = String(baseline - step)
            case .missing: value = "null"
            case .same: value = String(baseline)
            case .newer: value = String(baseline + step)
            }
            let field = #""modified":"#
            return row.replacingOccurrences(of: field + String(baseline), with: field + value)
        }
    }

    static func reader(_ rows: [String]) -> OmniPlanReader {
        let source = #"""
        {"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],
         "capabilities":{"notes":true,"deferred":true,"append":true,"drop":true,"planned":true,
                         "sequential":true,"autoComplete":true},
         "count":\#(rows.count),"items":[\#(rows.joined(separator: ","))]}
        """#
        return OmniPlanReader { Data(source.utf8) }
    }

    static let fake = #"""
    function FakeApp() {
      return {defaultDocument:{id:()=>"test"}, evaluateJavascript: program=>{
        function make(id) {
           return {id:{primaryKey:id},project:null,containingProject:null,parent:null,
            completed:false,modified:new Date(1800000000000),repetitionRule:null,
            plannedDate:new Date(1800000000000),hasChildren:false,sequential:false,completedByChildren:false,
            dueDate:null,deferDate:null,dropDate:null,note:'原始备注',
            appendStringToNote(value){this.note+=value},drop(series){if(series)throw Error();this.dropDate=new Date()}}
        }
        const item=make("item"), second=make("second")
        const Task={byIdentifier:id=>({item,second})[id]}
        __setup__
        const answer=Function('Task','return '+program)(Task)
        __verify__
        return answer
      }}
    }
    """#

    static func transport(_ expression: String = OmniAction.expression, setup: String = "",
                          verify: String = "") -> OmniTaskWriter.Transport {
        let source = fake.replacingOccurrences(of: "__setup__", with: setup)
            .replacingOccurrences(of: "__verify__", with: verify) + "\n" +
            OmniTaskWriteScript.program(expression).replacingOccurrences(of: "Application(", with: "FakeApp(")
        return { data in
            guard !source.contains("Application(") else { throw PlanPolicy.invalid }
            return try OmniFocusScript.run(data, source: source, outputLimit: OmniAction.Limits.responseBytes)
        }
    }

    @MainActor static var enabled: ExtensionPreferences {
        var p = ExtensionPreferences()
        p.set(.omniFocus, enabled: true)
        return p
    }

    @MainActor static func isolated(_ rows: [String] = [row],
        _ block: @MainActor (PlanStore, OmniRefreshController, PlanItem) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(try await reader(rows).readSnapshot(), links: [])
        let sync = OmniRefreshController(checkpoint: OmniWriteCheckpoint(home: home)) { _ in throw PlanPolicy.invalid }
        sync.configure(enabled, foreground: true, blocked: true)
        let item = try #require(store.items.first(where: { $0.remoteID == "item" }))
        try await block(store, sync, item)
    }
}

@MainActor @Suite("单任务高级操作与临时备注")
struct OmniActionTests {
    typealias F = OmniActionFixture
    enum AmbiguousActionReply: String, CaseIterable, Sendable {
        case empty = "{}"
        case duplicateFailure = #"{"failure":"stale","failure":"stale"}"#
        case duplicateID = #"{"id":"item","id":"item","kind":"drop"}"#
        case duplicateKind = #"{"id":"item","kind":"drop","kind":"drop"}"#
    }

    @Test func noteAccessAndConflicts() async throws {
        try await F.isolated { store, sync, item in
            let v = store.generation
            let result = try await OmniAction.run(.view, date: nil, item: item, version: v, store: store,
                sync: sync, preferences: { F.enabled }, reader: F.reader([]), transport: F.transport(), links: { [] })
            guard case .note(let text) = result else { throw PlanPolicy.invalid }
            #expect(text == "原始备注" && v == store.generation && !sync.requiresRefresh)
            let note = "记录 09:30 会议，10:00 核对"
            let action = try OmniAction(item: item, store: store, kind: .view)
            let body = try await action.send(transport: F.transport(setup: "item.note='\(note)'"))
            #expect(body == note)
            var checks = 0
            await #expect(throws: Problem.self) {
                try await OmniAction.run(.view, date: nil, item: item, version: v, store: store, sync: sync,
                    preferences: { checks += 1; return checks == 1 ? F.enabled : ExtensionPreferences() },
                    reader: F.reader([]), transport: F.transport(), links: { [] })
            }
            for setup in ["item.modified=new Date()", "item.note='测'.repeat(30000)", "item.parent=second"] {
                await #expect(throws: TaskNotCreated.self) {
                    try await OmniAction(item: item, store: store, kind: .view).send(transport: F.transport(setup: setup))
                }
            }
            #expect(throws: Problem.self) { try OmniAction(item: item, store: store, kind: .append) }
            #expect(throws: Problem.self) { try OmniAction(item: item, store: store, kind: .sequence) }
        }
    }

    @Test("放弃状态已相符时仍须核对回读修订", arguments: F.ReadbackRevision.allCases)
    func dropOnlyOnVerifiedReadback(_ revision: F.ReadbackRevision) async throws {
        try await F.isolated { store, sync, item in
            let updated = F.row.replacingOccurrences(of: "open", with: "dropped")
            let version = store.generation
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let host = F.transport()
            do {
                let result = try await OmniAction.run(.drop, date: nil, item: item, version: version, store: store,
                    sync: sync, preferences: { F.enabled }, reader: F.reader([revision.applying(to: updated)]),
                    transport: { input in
                        calls.withLock { $0 += OmniWritePolicy.one }
                        return try host(input)
                    }, links: { [] })
                guard case .saved(let saved) = result else { throw PlanPolicy.invalid }
                #expect(revision.accepted && saved.status == .cancelled && !sync.requiresRefresh)
            } catch let error as Problem {
                #expect(!revision.accepted && error.message == OmniAction.uncertain)
                #expect(sync.requiresRefresh && sync.paused && store.items == [item])
                try store.checkRevision(version)
                #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
            }
            #expect(calls.withLock { $0 } == OmniWritePolicy.one)
        }
    }

    @Test(arguments: AmbiguousActionReply.allCases)
    func noReplayAfterLostReceipt(_ reply: AmbiguousActionReply) async throws {
        try await F.isolated { store, sync, item in
            let version = store.generation
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let reader = OmniPlanReader {
                Issue.record("未核实的回执不能触发回读")
                throw OmniSafety.unknown
            }
            for _ in 0..<2 {
                await #expect(throws: Problem.self) {
                    try await OmniAction.run(.drop, date: nil, item: item, version: version, store: store,
                        sync: sync, preferences: { F.enabled }, reader: reader,
                        transport: { _ in
                            calls.withLock { $0 += OmniWritePolicy.one }
                            return Data(reply.rawValue.utf8)
                        }, links: { [] })
                }
                #expect(sync.requiresRefresh && store.generation == version)
                let pending = try OmniWriteCheckpoint(home: store.reportHome).pending()
                #expect(pending != nil)
            }
            #expect(calls.withLock { $0 } == OmniWritePolicy.one)
        }
    }

    @Test func groupingAndDefer() async throws {
        let child = F.second.replacingOccurrences(of: #""parentID":null"#, with: #""parentID":"item""#)
        try await F.isolated([F.row,child]) { store, _, item in
            #expect(throws: Problem.self) { try OmniAction(item: item, store: store, kind: .drop) }
            let group = "item.hasChildren=true;item.children=[second]"
            for kind in [OmniAction.Kind.sequence, .autoComplete] {
                _ = try await OmniAction(item: item, store: store, kind: kind).send(transport: F.transport(setup: group))
            }
            let next = try OmniAction(item: item, store: store, kind: .deferred, date: F.start)
            _ = try await next.send(transport: F.transport(setup: group))
            await #expect(throws: TaskNotCreated.self) {
                try await next.send(transport: F.transport(setup: group + "; item.deferDate=new Date()"))
            }
        }
    }

    @Test func postReceiptFailuresStayLockedAndDoNotMerge() async throws {
        let dropped = F.row.replacingOccurrences(of: "open", with: "dropped")
        for snapshot in [[], [F.second], [F.row], [dropped]] {
            try await F.isolated { store, sync, item in
                let version = store.generation
                await #expect(throws: Problem.self) {
                    try await OmniAction.run(.drop, date: nil, item: item, version: version, store: store,
                        sync: sync, preferences: { F.enabled }, reader: F.reader(snapshot),
                        transport: F.transport(), links: { throw TaskNotCreated("模拟回读失败") })
                }
                #expect(sync.requiresRefresh && store.generation == version && store.items == [item])
                #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
            }
        }
    }

    @Test func deadlinesPrecisionAndUnexpectedReceiptFields() async throws {
        try await F.isolated { store, _, item in
            let date = Date(timeIntervalSince1970: 1_092_250_123.001)
            let value = try OmniAction(item: item, store: store, kind: .deferred, date: date)
            _ = try await value.send(transport: F.transport(verify:
                "if(item.deferDate.getTime()!==1092250123001) throw Error()"))
            let conflict = F.transport(setup: "item.dueDate = new Date(0); item.effectiveDueDate = new Date(1800000000000)",
                                       verify: "if(item.deferDate!==null) throw Error()")
            await #expect(throws: TaskNotCreated.self) { try await value.send(transport: conflict) }
            await #expect(throws: Problem.self) {
                try await value.send(transport: { _ in
                    Data(#"{"kind":"deferred","id":"item","failure":null}"#.utf8)
                })
            }
        }
    }

    @Test func preserveNoteAndAvoidDuplicateLink() throws {
        let address = TaskBacklink(key: .init(library: UUID(), document: UUID()), id: UUID()).address
        let payload: [String:Any] = ["kind":"append","address":address,
            "target":["id":"item","modified":F.revision,"group":false] as [String:Any]]
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        for initial in ["", "item.note+='\\n\(address)'"] {
            let result = try F.transport(setup: initial, verify:
                "if(item.note!=='原始备注\\n\(address)') throw Error()")(bytes)
            let body = try JSONDecoder().decode(OmniAction.Reply.self, from: result)
            #expect(body.id == "item" && body.body == nil && body.kind == "append")
        }
    }
}
