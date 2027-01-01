import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

private enum ReliabilityHost {
    typealias F = OmniActionFixture
    typealias Row = [String: Any]
    enum Move: CaseIterable, Sendable {
        case original, accepted, wrongParent, projectSeries, parentSeries, becameGroup
        case closedParent, droppedAncestor, staleRevision, missingRevision
    }
    enum Tags: CaseIterable, Sendable { case original, accepted, exclusive, dropped, unavailable }
    static let source = "first", destination = "other", parent = "second", task = "item"
    static let tagIDs = ["left", "right"]
    static let name = "同名项目"

    static func reader(move: Move = .original, tags: Tags = .original,
                       planned: Date? = nil, repeatingSource: Bool = false) -> OmniPlanReader {
        OmniPlanReader {
            let projects: [Row] = [source, destination].map { id in
                ["id": id, "name": name, "status": "active", "folderID": NSNull(),
                 "repeating": id == source ? repeatingSource : move == .projectSeries]
            }
            let group: Row = ["id": "group", "path": ["分组"]]
            let children: [Row] = tagIDs.map { ["id": $0, "path": ["分组", $0]] }
            let directory = [group] + children
            let rows: [Row] = try [task, parent].map { id in
                var row = try #require(JSONSerialization.jsonObject(with: Data(F.row.utf8)) as? Row)
                row["id"] = id
                let original = id == task && move == .original
                row["project"] = ["id": original ? source : destination, "path": [name]] as Row
                if id == task {
                    if let planned { row["planned"] = milliseconds(planned) }
                    if move != .original && move != .wrongParent { row["parentID"] = parent }
                    if tags != .original { row["tags"] = children }
                    if move == .staleRevision || move == .missingRevision {
                        var state = try #require(row["completionState"] as? Row)
                        if move == .staleRevision { state["modified"] = F.revision - 1 }
                        else { state["modified"] = NSNull() }
                        row["completionState"] = state
                    }
                } else if move == .parentSeries {
                    row["completionState"] = ["repeating": true, "past": false, "modified": F.revision] as Row
                } else if move == .closedParent {
                    row["status"] = TaskLinkStatus.completed.rawValue
                    row["completed"] = F.revision
                }
                return row
            }
            var items = rows
            if move == .becameGroup {
                var child = rows[0]
                child["id"] = "third"
                child["parentID"] = task
                items.append(child)
            } else if move == .droppedAncestor {
                var ancestor = rows[1]
                ancestor["id"] = "ancestor"
                ancestor["status"] = TaskLinkStatus.dropped.rawValue
                items[1]["parentID"] = ancestor["id"]
                items.append(ancestor)
            }
            var snapshot: Row = [
                "projects": projects, "projectCount": projects.count, "folderCount": Int.zero, "folders": [],
                "tags": directory, "tagCount": directory.count, "count": items.count, "items": items,
                "capabilities": ["planned": true], "droppedTagIDs": tags == .dropped ? ["group"] : []
            ]
            if tags != .unavailable { snapshot["mutuallyExclusiveTagIDs"] = tags == .exclusive ? ["group"] : [] }
            return try JSONSerialization.data(withJSONObject: snapshot)
        }
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    static func receipt(_ id: String = task) -> OmniTaskWriter {
        OmniTaskWriter { _ in try JSONEncoder().encode(["id": id]) }
    }
}

@MainActor @Suite("同步可靠性与多端变更")
struct OmniReliabilityTests {
    private typealias F = OmniActionFixture
    private typealias Host = ReliabilityHost

    @Test("同名项目间移动前核实两端的重复规则、项目关闭与任务继承完成")
    func movePreflight() async throws {
        let before = OmniTaskValues(title: "测试", projectID: Host.source, parentID: nil, tagIDs: [],
                                    planned: F.start, due: nil, completed: false)
        var after = before
        after.projectID = Host.destination
        let change = OmniTaskChange(id: Host.task, before: before, after: after, note: nil)
        for mutation in ["", "source.repetitionRule = {}", "destination.repetitionRule = {}",
                         "source.completed = true", "source.effectiveCompletionDate = new Date()",
                         "source.dropDate = new Date()", "source.effectiveDropDate = new Date()",
                         "item.effectiveCompletionDate = new Date()", "destination.effectiveCompletionDate = new Date()"] {
            let script = #"""
            function simulate(request) {
                const item = Task.byIdentifier(request.id), flattenedTasks = [item]
                const flattenedProjects = [request.before.projectID,request.after.projectID].map(id => ({
                    id:{primaryKey:id},name:'同名项目',completed:false,dropDate:null,repetitionRule:null
                }))
                const source = flattenedProjects[0], destination = flattenedProjects[1]
                item.containingProject = source
                item.name = request.before.title
                item.tags = []
                \#(mutation)
                function moveTasks(tasks,to) {tasks[0].containingProject = to}
                return (\#(OmniTaskWriteScript.expression))(request)
            }
            """#
            let expected = mutation.isEmpty ? Host.destination : Host.source
            let transport = F.transport(script, verify: "if(item.containingProject.id.primaryKey !== '\(expected)') throw Error()")
            let writer = OmniTaskWriter(transport: transport)
            if mutation.isEmpty {
                #expect(try await writer.write(change).id == Host.task)
            } else {
                await #expect(throws: TaskNotCreated.self) { try await writer.write(change) }
            }
        }
    }

    @Test("移动后项目和上级需要与预览一致，回读时再次检查重复系列与新子任务",
          arguments: ReliabilityHost.Move.allCases)
    fileprivate func movedTask(_ move: ReliabilityHost.Move) async throws {
        try await F.isolated { store, sync, _ in
            try store.mergeSnapshot(try await Host.reader().readSnapshot(), links: [])
            let original = try #require(store.items.first { $0.remoteID == Host.task })
            var draft = try OmniEditDraft(target: .edit(original), catalog: store.catalog,
                                          items: store.items, version: store.generation)
            draft.selectProject(Host.destination)
            draft.values.parentID = Host.parent
            let outcome = try await OmniWriteback().apply(draft, store: store, sync: sync,
                preferences: { F.enabled }, writer: Host.receipt(), reader: Host.reader(move: move), links: { [] })
            if move == .accepted {
                guard case .saved(let moved) = outcome else { throw PlanPolicy.invalid }
                #expect(moved.id == original.id && moved.project?.id == Host.destination)
                #expect(store.catalog?.parents[Host.task] == Host.parent && !sync.requiresRefresh)
            } else {
                guard case .needsRefresh = outcome else { throw PlanPolicy.invalid }
                #expect(store.generation == draft.version && sync.requiresRefresh)
                #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
            }
        }
    }

    @Test("回读标签标识相同，互斥规则和停用状态仍需有效", arguments: ReliabilityHost.Tags.allCases)
    fileprivate func changedTagDirectory(_ tags: ReliabilityHost.Tags) async throws {
        try await F.isolated { store, sync, _ in
            try store.mergeSnapshot(try await Host.reader().readSnapshot(), links: [])
            let original = try #require(store.items.first { $0.remoteID == Host.task })
            var draft = try OmniEditDraft(target: .edit(original), catalog: store.catalog,
                                          items: store.items, version: store.generation)
            draft.values.tagIDs = Host.tagIDs
            let outcome = try await OmniWriteback().apply(draft, store: store, sync: sync,
                preferences: { F.enabled }, writer: Host.receipt(), reader: Host.reader(tags: tags), links: { [] })
            if tags == .accepted {
                guard case .saved(let saved) = outcome else { throw PlanPolicy.invalid }
                #expect(saved.tags.map(\.id) == Host.tagIDs && !sync.requiresRefresh)
            } else {
                guard case .needsRefresh = outcome else { throw PlanPolicy.invalid }
                #expect(sync.requiresRefresh)
                if tags != .original { #expect(store.generation == draft.version) }
            }
        }
    }

    @Test("拒绝和成功回执都只允许约定字段")
    func ambiguousReply() async throws {
        let after = OmniTaskValues(title: "测试", projectID: nil, parentID: nil, tagIDs: [],
                                   planned: nil, due: nil, completed: false)
        let create = OmniTaskChange(id: nil, before: nil, after: after, note: nil)
        for raw in [#"{"id":"item","id":"item"}"#, #"{"failure":"stale","failure":"stale"}"#,
                    #"{"failure":"stale","id":null}"#, #"{"failure":"stale","extra":"value"}"#,
                    #"{"id":"item","failure":null}"#, #"{"id":"item","extra":"value"}"#] {
            let writer = OmniTaskWriter { _ in Data(raw.utf8) }
            await #expect(throws: Problem.self) { try await writer.write(create) }
        }
    }
}

extension OmniReliabilityTests {
    private func batch(_ items: [PlanItem], store: PlanStore) throws -> OmniBatch {
        let calendar = PlanPolicy.calendar
        let day = try #require(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: F.start)))
        return try OmniBatch(choices: items.map { ($0, day) }, filter: PlanFilter(), store: store)
    }

    private func moved(_ date: Date) -> String {
        F.row.replacingOccurrences(of: "\"planned\":\(F.revision)", with: "\"planned\":\(Host.milliseconds(date))")
    }

    @Test("第一项生效后另一端修改了第二项，已核实和未执行分开保留")
    func batchInterruptedAfterFirstSetter() async throws {
        try await F.isolated([F.row, F.second]) { store, sync, item in
            let plan = try batch(store.items, store: store)
            let first = try #require(plan.entries.first)
            let second = try #require(plan.entries.last)
            try #require(first.id == item.id && first.id != second.id)
            let script = F.transport(OmniBatch.expression, setup: """
            let current = item.plannedDate
            Object.defineProperty(item,'plannedDate',{
                get(){return current},set(value){current=value;second.repetitionRule={}}
            })
            """, verify: "if(second.plannedDate.getTime() !== \(F.revision)) throw Error()")
            let updated = F.second.replacingOccurrences(of: "\"repeating\":false", with: "\"repeating\":true")
            let outcome = try await plan.submit(ids: [item.id, second.id], store: store, sync: sync,
                preferences: { F.enabled }, reader: F.reader([moved(first.desired), updated]),
                transport: script, links: { [] })
            #expect(outcome.states == [item.id: .verified, second.id: .untouched])
            #expect(sync.requiresRefresh)
            #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
            let reopened = OmniRefreshController(checkpoint: .init(home: store.reportHome)) { _ in
                Issue.record("核对中断结果不应调用外部宿主")
                throw PlanPolicy.invalid
            }
            defer { reopened.stop() }
            reopened.configure(F.enabled, foreground: true, blocked: false)
            let recovery = try #require(try reopened.inspectCheckpoint())
            #expect(recovery.operation == .batch && reopened.requiresRefresh)
            #expect(recovery.subjects.map(\.id) == [item.id, second.id])
            #expect(recovery.subjects.map(\.state) == [.verified, .untouched])
            #expect(throws: Problem.self) { try reopened.beginWrite(.editor) }
        }
    }

    @Test("单项改期回读日期相符时仍须核对原任务修订", arguments: F.ReadbackRevision.allCases)
    func singleTaskReadback(_ revision: OmniActionFixture.ReadbackRevision) async throws {
        try await F.isolated { store, sync, item in
            var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog,
                                          items: store.items, version: store.generation)
            let calendar = PlanPolicy.calendar
            let desired = try #require(calendar.date(byAdding: .day, value: OmniWritePolicy.one, to: F.start))
            draft.values.planned = desired
            let calls = OSAllocatedUnfairLock(initialState: Int.zero)
            let writer = OmniTaskWriter { _ in
                calls.withLock { $0 += OmniWritePolicy.one }
                return try JSONEncoder().encode(["id": Host.task])
            }
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync,
                preferences: { F.enabled }, writer: writer, reader: F.reader([revision.applying(to: moved(desired))]),
                links: { [] })
            #expect(calls.withLock { $0 } == OmniWritePolicy.one)
            if revision.accepted {
                guard case .saved(let saved) = result else { throw PlanPolicy.invalid }
                #expect(saved.remotePlan == calendar.startOfDay(for: desired) && !sync.requiresRefresh)
            } else {
                guard case .needsRefresh(let reason) = result else { throw PlanPolicy.invalid }
                #expect(reason == OmniWritePolicy.reconcile && sync.requiresRefresh && sync.paused)
                #expect(store.items == [item] && store.catalog?.completionStates?[Host.task]?.modified == F.revision)
                try store.checkRevision(draft.version)
                #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
            }
        }
    }

    @Test("批量改期回读日期相符，旧副本不得覆盖较新版本")
    func staleBatchReplica() async throws {
        try await F.isolated { store, sync, item in
            let plan = try batch([item], store: store)
            let first = try #require(plan.entries.first)
            let stale = moved(first.desired).replacingOccurrences(of: "\"modified\":\(F.revision)",
                                                                 with: "\"modified\":\(F.revision - 1)")
            let result = try await plan.submit(ids: [item.id], store: store, sync: sync,
                preferences: { F.enabled }, reader: F.reader([stale]),
                transport: F.transport(OmniBatch.expression), links: { [] })
            #expect(result.states[item.id] == .unknown && sync.requiresRefresh)
            #expect(store.generation == plan.version && store.items == [item])
        }
    }

    @Test("改期后项目变成重复系列，即使日期吻合也无法确认")
    func batchProjectBecameSeries() async throws {
        try await F.isolated { store, sync, _ in
            try store.mergeSnapshot(try await Host.reader().readSnapshot(), links: [])
            let item = try #require(store.items.first { $0.remoteID == Host.task })
            let plan = try batch([item], store: store)
            let first = try #require(plan.entries.first)
            let result = try await plan.submit(ids: [item.id], store: store, sync: sync,
                preferences: { F.enabled }, reader: Host.reader(planned: first.desired, repeatingSource: true),
                transport: { _ in Data(#"{"attempted":1,"applied":1}"#.utf8) }, links: { [] })
            #expect(result.states[item.id] == .unknown && sync.requiresRefresh)
        }
    }

    @Test("无效批量数不参与回执范围计算")
    func batchCountOutOfBounds() {
        let receipt = Data(#"{"attempted":0,"applied":0}"#.utf8)
        for count in [Int.min, Int.zero, OmniBatch.Policy.limit + 1] {
            #expect(throws: Problem.self) { try OmniBatch.Receipt.checked(receipt, count: count) }
        }
        for duplicate in [#"{"attempted":1,"attempted":0,"applied":0}"#,
                          #"{"attempted":1,"applied":1,"applied":1}"#,
                          #"{"failure":"permission","failure":"permission"}"#] {
            #expect(throws: Problem.self) { try OmniBatch.Receipt.checked(Data(duplicate.utf8), count: 1) }
        }
    }

    @Test("重复父任务完成后的历史副本必须能逐条对应旧子项与父链", arguments: ["same", "foreign", "detached"])
    func historicalChildren(_ scenario: String) async throws {
        let parent = F.row.replacingOccurrences(of: "\"repeating\":false", with: "\"repeating\":true")
        let child = F.second.replacingOccurrences(of: "\"parentID\":null", with: "\"parentID\":\"item\"")
        func history(_ row: String) -> String {
            row.replacingOccurrences(of: "\"past\":false", with: "\"past\":true")
                .replacingOccurrences(of: "\"open\"", with: "\"completed\"")
                .replacingOccurrences(of: "\"completed\":null", with: "\"completed\":\(F.revision)")
                .replacingOccurrences(of: "\"item\"", with: "\"item.0\"")
                .replacingOccurrences(of: "\"second\"", with: scenario == "foreign" ? "\"third.1\"" : "\"second.1\"")
        }
        try await F.isolated([parent, child]) { store, sync, item in
            sync.configure(F.enabled, foreground: true, blocked: false)
            let copy = history(scenario == "detached" ? F.second : child)
            let reader = F.reader([parent, child, history(parent), copy])
            let writer = OmniTaskWriter { _ in Data(#"{"id":"item","occurrenceID":"item.0"}"#.utf8) }
            let outcome = try await OmniWriteback().toggleCompletion(item, store: store, preferences: { F.enabled },
                sync: sync, writer: writer, reader: reader, links: { [] })
            if scenario == "same" {
                guard case .saved(let completed) = outcome else { throw PlanPolicy.invalid }
                #expect(completed.remoteID == "item.0" && completed.status == .done)
                #expect(store.catalog?.parents["second.1"] == completed.remoteID && !sync.requiresRefresh)
            } else {
                guard case .needsRefresh = outcome else { throw PlanPolicy.invalid }
                #expect(sync.requiresRefresh)
                #expect(throws: Problem.self) { try sync.beginWrite(.completion) }
            }
        }
    }
}
