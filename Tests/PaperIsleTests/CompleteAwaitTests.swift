import Foundation
import Testing
import os
import IsleCore
@testable import PaperIsle

@Suite("完成并等待及分步恢复")
struct CompleteAwaitTests {
    static let follow = Date(timeIntervalSince1970: 2_000_000_000)
    static let title = "等待确认"
    private enum AmbiguousReceipt {
        static let rejected = "duplicateRejection", created = "duplicateCreation", completed = "duplicateCompletion"
        static let rejection = Data(#"{"rejected":true,"rejected":true}"#.utf8)
        static let creation = Data(#"{"id":"new","id":"new"}"#.utf8)
        static let completion = Data(#"{"id":"item","id":"item"}"#.utf8)
    }
    static func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func journalCAS() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let journal = AwaitJournal(home: home)
        let record = AwaitRecord(token: UUID(), source: "original", instance: UUID(), modified: 1_800_000_000_000,
            project: "work", parent: nil, tag: "wait", follow: Self.follow, titleDigest: AwaitRecord.digest(Self.title),
            documents: [], started: Date())
        try journal.change(nil, to: record)
        #expect(throws: Problem.self) { try journal.change(nil, to: record) }
        #expect(throws: Problem.self) { try journal.clearHistory() }
        let bytes = try Data(contentsOf: home.appending(path: AwaitJournal.Policy.file))
        #expect(!String(decoding: bytes, as: UTF8.self).contains(Self.title))
        var hostile = record
        hostile.folders = ["branch", "branch"]
        #expect(throws: Problem.self) { try hostile.validate() }
        var state = record
        state.phase = .completing
        #expect(throws: Problem.self) { try journal.change(record, to: state) }
        state.waiting = "new"
        var last = record
        for phase in [AwaitPhase.identified,.created,.completing,.linking] {
            state.phase = phase
            try journal.change(last, to: state)
            #expect(try AwaitJournal(home: home).read().pending == state)
            last = state
        }
        #expect(throws: Problem.self) { try journal.change(record, to: nil) }
        try journal.change(state, to: nil, live: ["new"])
        #expect(try journal.read().origins["new"]?.source == record.source)
        try journal.clearHistory()
        #expect(try journal.read().origins.isEmpty)
    }

    @Test func hostScript() async throws {
        let fixture = #"""
        const Project = { Status:{Active:'active', Done:'done', Dropped:'dropped'} }
        const ownerProject = {id:{primaryKey:"project"},status:"active",parentFolder:null,completedByChildren:false}
        const waitTag = {id:{primaryKey:"wait"},status:"held"}
        const Tag = {Status:{OnHold:'held'}, byIdentifier: id => waitTag}
        function MakeTask(name,owner) {
            if (owner !== ownerProject || name !== request.title) throw Error()
            this.id = {primaryKey:'new'}
            this.addTags = tags => { if (tags[0] !== waitTag) throw Error() }
        }
        const original = lookup('item')
        original.containingProject = ownerProject
        original.tags = []
        original.markComplete = () => {original.completed=true}
        const pendingItem = lookup('second')
        pendingItem.containingProject = ownerProject
        pendingItem.tags = [waitTag]
        pendingItem.deferDate = new Date(request.follow)
        """#
        let js = AwaitCommand.expression.replacingOccurrences(of: "const r = request.target", with: fixture + "\nconst r = request.target")
            .replacingOccurrences(of: "new Task(", with: "new MakeTask(")
        let target = OmniTarget(id: "item", modified: OmniActionFixture.revision, project: "project", parent: nil, group: false)
        let create = AwaitCommand(target: target, tag: "wait", follow: Self.follow, title: Self.title, waiting: nil, revision: nil)
        let finish = AwaitCommand(target: target, tag: "wait", follow: Self.follow, title: nil, waiting: "second", revision: target.modified)
        let transport = OmniActionFixture.transport(js)
        #expect(try await create.send(transport) == "new")
        #expect(try await finish.send(transport) == "item")
        let blocked = OmniActionFixture.transport(js.replacingOccurrences(of: "completedByChildren:false", with: "completedByChildren:true"))
        await #expect(throws: TaskNotCreated.self) { try await create.send(blocked) }
        for change in ["parentFolder:{id:{primaryKey:'other'},parent:null}", "parentFolder:null,dueDate:new Date(1)"] {
            let unsafe = OmniActionFixture.transport(js.replacingOccurrences(of: "parentFolder:null", with: change))
            await #expect(throws: TaskNotCreated.self) { try await create.send(unsafe) }
            await #expect(throws: TaskNotCreated.self) { try await finish.send(unsafe) }
        }
    }

    @Test func workdays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let friday = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 6, hour: 10)))
        let tuesday = try AwaitRecord.followDate(from: friday, days: 2, calendar: calendar)
        #expect(calendar.component(.day, from: tuesday) == 10)
        #expect(calendar.component(.hour, from: tuesday) == 10)
        #expect(throws: Problem.self) { try AwaitRecord.followDate(from: friday, days: 0) }
    }

    static func snapshot(_ step: Int, scenario: String = "") throws -> Data {
        typealias Row = [String:Any]
        let tag: Row = ["id":"wait","path":["等回复"]]
        let project: Row = ["id":"project","path":["项目"]]
        var rows = [Row]()
        for id in step == 0 ? ["item"] : ["item","new"] {
            let done = step == 2 && id == "item"
            var row = try #require(JSONSerialization.jsonObject(with: Data(OmniActionFixture.row.utf8)) as? Row)
            row["id"] = id
            row["project"] = project
            if done { row["status"] = "completed"; row["completed"] = 1_800_000_000_001 as Int64 }
            if id == "new" {
                row["title"] = scenario == "mismatch" ? "已修改" : title
                row["tags"] = [tag]
                row["planned"] = NSNull()
                var meta = try #require(row["taskMeta"] as? Row)
                meta["deferDate"] = Int64(follow.timeIntervalSince1970 * 1000)
                row["taskMeta"] = meta
            }
            rows.append(row)
        }
        var projectRow: Row = ["id":"project","name":"项目","folderID":NSNull(),"repeating":false,
                               "completedByChildren":false,"status":"active"]
        var folders = [Row]()
        if scenario == "moved" && step > 0 {
            projectRow["folderID"] = "private"
            folders = [["id":"private","name":"其他目录","parentID":NSNull()]]
            for i in rows.indices { rows[i]["project"] = ["id":"project","path":["其他目录","项目"]] }
        }
        if scenario == "deadline" { projectRow["dueDate"] = OmniActionFixture.revision }
        let result: Row = ["folders":folders,"folderCount":folders.count,"projectCount":1,"projects":[projectRow],
                            "tagCount":1,"tags":[tag],"tagMeta":["wait":["status":"onHold"]],
                            "capabilities":["deferred":true],"items":rows,"count":rows.count]
        return try JSONSerialization.data(withJSONObject: result)
    }

    @MainActor @Test(arguments: ["ok","createTimeout","readError","finishTimeout","linkFailed","rejected","revoked",
                               "expiredPreview","mismatch","moved","deadline","stillOpen","badReceipt",
                               AmbiguousReceipt.rejected, AmbiguousReceipt.created, AmbiguousReceipt.completed])
    func recovery(scenario: String) async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let step = OSAllocatedUnfairLock(initialState: 0)
        let permit = OmniRefreshController(checkpoint: .init(home: home)) { _ in throw PlanPolicy.invalid }
        permit.configure(OmniActionFixture.enabled, foreground: true, blocked: true)
        let authorization = permit.permit
        let reader = OmniPlanReader {
            let index = step.withLock { $0 }
            if scenario == "readError" && index == 1 { throw PlanPolicy.invalid }
            return try Self.snapshot(scenario == "stillOpen" ? min(index, 1) : index, scenario: scenario)
        }
        try store.mergeSnapshot(try await reader.readSnapshot(), links: [])
        let original = try #require(store.items.first)
        var item = original
        let key = EntryKey(library: UUID(), document: UUID())
        if scenario == "linkFailed" || scenario == "ok" {
            try item.appendMaterials([.init(key: key, anchor: nil)])
            try store.save(item, replacing: original)
        }
        let settings = ActionPreferences(home: home)
        var values = settings.values
        values.rules.waitingTag = "wait"
        try settings.save(values)
        let journal = AwaitJournal(home: home)
        let operation = AwaitOperation(store: store, sync: permit, journal: journal, settings: settings,
            reader: reader, transport: { input in
                let index = step.withLock { $0 += 1; return $0 }
                if scenario == "rejected" { return Data(#"{"rejected":true}"#.utf8) }
                if scenario == AmbiguousReceipt.rejected { return AmbiguousReceipt.rejection }
                if scenario == AmbiguousReceipt.created { return AmbiguousReceipt.creation }
                if scenario == AmbiguousReceipt.completed && index > OmniWritePolicy.one { return AmbiguousReceipt.completion }
                if scenario == "revoked" { authorization.invalidate() }
                if scenario == "badReceipt" { return Data(#"{"id":"item"}"#.utf8) }
                if (scenario == "createTimeout" && index == 1) || (scenario == "finishTimeout" && index == 2) {
                    throw PlanPolicy.invalid
                }
                return Data((index == 1 ? #"{"id":"new"}"# : #"{"id":"item"}"#).utf8)
            }, preferences: { OmniActionFixture.enabled }, links: { [] },
            available: { _ in scenario != "linkFailed" || step.withLock { $0 } < 2 })
        let version = store.generation
        if scenario == "expiredPreview" { authorization.invalidate() }
        do {
            try await operation.start(item: item, title: Self.title, tag: "wait", follow: Self.follow,
                                      attach: true, version: version, permit: authorization)
            #expect(scenario == "ok")
        } catch {
            if scenario == "ok" { throw error }
        }
        let pending = try journal.read().pending
        switch scenario {
        case "ok":
            #expect(pending == nil && !permit.requiresRefresh)
            #expect(store.items.first { $0.remoteID == "new" }?.documentKeys == [key])
            #expect(store.items.first { $0.remoteID == "item" }?.status == .done)
        case "expiredPreview", "deadline":
            #expect(pending == nil && !permit.requiresRefresh)
            #expect(step.withLock { $0 } == 0)
        case "moved", "mismatch":
            #expect(pending?.phase == .identified)
            #expect(step.withLock { $0 } == 1)
            #expect(store.generation == version)
        case "rejected": #expect(pending == nil && !permit.requiresRefresh)
        case "createTimeout", "badReceipt", AmbiguousReceipt.rejected, AmbiguousReceipt.created:
            #expect(pending?.phase == .creating)
            #expect(step.withLock { $0 } == 1)
        case "finishTimeout", "stillOpen", AmbiguousReceipt.completed: #expect(pending?.phase == .completing)
        case "linkFailed": #expect(pending?.phase == .linking)
        default: #expect(pending?.phase == .identified)
        }
        if pending != nil {
            #expect(permit.requiresRefresh)
            #expect(try OmniWriteCheckpoint(home: home).pending() != nil)
            let count = step.withLock { $0 }
            await #expect(throws: (any Error).self) {
                try await operation.start(item: item, title: Self.title, tag: "wait", follow: Self.follow,
                                          attach: true, version: version, permit: authorization)
            }
            #expect(step.withLock { $0 } == count)
            if ["finishTimeout", "linkFailed", "readError", "stillOpen"].contains(scenario) {
                // Simulate the full manual synchronization after reopening.
                let newStore = PlanStore(home: home)
                let reopened = OmniPlanReader {
                    let index = step.withLock { $0 }
                    return try Self.snapshot(scenario == "stillOpen" ? 1 : index)
                }
                try newStore.mergeSnapshot(try await reopened.readSnapshot(), links: [])
                do {
                    let lease = try OmniWriteCheckpoint(home: home).acquire()
                    let marker = try lease.pending()
                    try lease.clear(try #require(marker))
                }
                let newSync = OmniRefreshController(checkpoint: .init(home: home)) { _ in throw PlanPolicy.invalid }
                newSync.configure(OmniActionFixture.enabled, foreground: true, blocked: true)
                let retry = AwaitOperation(store: newStore, sync: newSync, journal: journal, settings: settings,
                    reader: reopened, transport: { input in
                        let n = step.withLock { $0 += 1; return $0 }
                        guard scenario == "readError", n == 2,
                              let command = try JSONSerialization.jsonObject(with: input) as? [String:Any],
                              command["waiting"] as? String == "new", command["title"] == nil
                        else { throw PlanPolicy.invalid }
                        return Data(#"{"id":"item"}"#.utf8)
                    },
                    preferences: { OmniActionFixture.enabled }, links: { [] }, available: { _ in true })
                let checkpoint = try #require(pending)
                if scenario == "stillOpen" {
                    await #expect(throws: Problem.self) { try await retry.recover(checkpoint, permit: newSync.permit) }
                    #expect(try journal.read().pending == checkpoint)
                    #expect(step.withLock { $0 } == count)
                    return
                }
                try await retry.recover(checkpoint, permit: newSync.permit)
                #expect(step.withLock { $0 } == 2)
                #expect(newStore.items.first { $0.remoteID == "item" }?.status == .done)
                #expect(try journal.read().pending == nil)
                if scenario == "linkFailed" {
                    #expect(newStore.items.first { $0.remoteID == "new" }?.documentKeys == [key])
                }
            }
        }
    }
}
