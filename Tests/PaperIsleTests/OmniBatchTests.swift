import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@MainActor @Suite("批量改期与部分失败")
struct OmniBatchTests {
    typealias F = OmniActionFixture
    private var tomorrow: Date { get throws {
        let c = PlanPolicy.calendar
        return try #require(c.date(byAdding: .day, value: 1, to: c.startOfDay(for: F.start)))
    } }
    private func make(_ store: PlanStore) throws -> OmniBatch {
        let day = try tomorrow
        return try OmniBatch(choices: store.items.map { ($0,day) }, filter: PlanFilter(), store: store)
    }
    private func moved(_ row: String) throws -> String {
        let date = try GanttMove.preservingTime(F.start, on: tomorrow, in: .current)
        return row.replacingOccurrences(of: #""planned":1800000000000"#,
            with: "\"planned\":" + String(Int64(date.timeIntervalSince1970 * 1000)))
    }
    @Test func completeAndStalePreview() async throws {
        try await F.isolated([F.row, F.second]) { store, sync, _ in
            let batch = try make(store)
            let ids = Set(batch.entries.map(\.id))
            #expect(ids.count == 2 && batch.excluded.isEmpty)
            let outcome = try await batch.submit(ids: ids, store: store, sync: sync, preferences: { F.enabled },
                reader: F.reader(try [moved(F.row),moved(F.second)]),
                transport: F.transport(OmniBatch.expression), links: { [] })
            #expect(outcome.complete && outcome.verified == 2 && !sync.requiresRefresh)
            #expect(throws: Problem.self) { try batch.selected(ids, store: store) }
        }
    }
    @Test func preflightIsAllOrNothing() async throws {
        try await F.isolated([F.row, F.second]) { store, sync, _ in
            let batch = try make(store)
            let ids = Set(batch.entries.map(\.id))
            for stale in ["second.modified=new Date()", "second.hasChildren=true", "second.repetitionRule={}",
                          "second.effectiveDueDate=new Date(0)", "second.containingProject=make('outside')"] {
                let transport = F.transport(OmniBatch.expression, setup: stale,
                    verify: "if(item.plannedDate.getTime()!==1800000000000) throw Error()")
                do {
                    _ = try await batch.submit(ids: ids, store: store, sync: sync, preferences: { F.enabled },
                        reader: F.reader([]), transport: transport, links: { [] })
                    Issue.record("应在预检阶段拒绝")
                } catch {
                    #expect(error.localizedDescription == OmniBatch.Policy.conflict.message)
                }
                #expect(!sync.requiresRefresh && store.generation == batch.version)
            }
        }
    }
    @Test func missingRowsNeverReplaceTheLastSnapshot() async throws {
        for reply in [[], [F.second]] {
            try await F.isolated { store, sync, item in
                let batch = try make(store)
                let version = store.generation
                let result = try await batch.submit(ids: [item.id], store: store, sync: sync,
                    preferences: { F.enabled }, reader: F.reader(reply),
                    transport: F.transport(OmniBatch.expression), links: { [] })
                #expect(result.states[item.id] == .unknown && sync.requiresRefresh)
                #expect(store.generation == version && store.items == [item])
                try store.checkRevision(version)
            }
        }
    }

    @Test func inheritedCompletionAndStaleDeadlineRejectBeforeMutation() async throws {
        try await F.isolated { store, sync, item in
            let batch = try make(store)
            let transport = F.transport(OmniBatch.expression,
                setup: "item.effectiveCompletionDate = new Date()",
                verify: "if(item.plannedDate.getTime()!==1800000000000) throw Error()")
            await #expect(throws: Problem.self) {
                try await batch.submit(ids: [item.id], store: store, sync: sync, preferences: { F.enabled },
                    reader: F.reader([]), transport: transport, links: { [] })
            }
            #expect(!sync.requiresRefresh && store.generation == batch.version)
        }
    }

    @Test func partialCommitLocksFurtherWrites() async throws {
        let third = F.row.replacingOccurrences(of: "item", with: "third")
        try await F.isolated([F.row, F.second, third]) { store, sync, _ in
            let batch = try make(store)
            let ids = batch.entries.map(\.id)
            let partial = F.transport(OmniBatch.expression, setup: """
            const third = make("third")
            Task.byIdentifier = id => ({item,second,third})[id]
            Object.defineProperty(second,'plannedDate',{get(){return new Date(1800000000000)},set(){throw Error()}})
            """)
            let outcome = try await batch.submit(ids: Set(ids), store: store, sync: sync, preferences: { F.enabled },
                reader: F.reader(try [moved(F.row), F.second, third]), transport: partial, links: { [] })
            #expect(ids.compactMap { outcome.states[$0] } == [.verified, .unknown, .untouched])
            #expect(sync.requiresRefresh)
            #expect(throws: Problem.self) { try sync.beginWrite(.editor) }
        }
    }
    @Test func malformedReceiptOrLostReadbackIsNotSuccess() async throws {
        for receipt in ["{}", #"{"attempted":2,"applied":2}"#, #"{"attempted":1,"applied":1}"#] {
            try await F.isolated { store, sync, item in
                let batch = try make(store)
                let outcome = try await batch.submit(ids: [item.id], store: store, sync: sync, preferences: { F.enabled },
                    reader: F.reader([F.row]), transport: { _ in Data(receipt.utf8) }, links: { [] })
                #expect(!outcome.complete && outcome.states[item.id] == .unknown && sync.requiresRefresh)
            }
        }
    }
    @Test func scopeInheritanceAndRecurringRows() async throws {
        let child = F.second.replacingOccurrences(of: #""parentID":null"#, with: #""parentID":"item""#)
            .replacingOccurrences(of: #""planned":1800000000000"#, with: #""planned":null"#)
        try await F.isolated([F.row, child]) { store, _, item in
            let batch = try make(store)
            #expect(batch.entries.isEmpty && batch.excluded.count == 2)
            let day = try tomorrow
            #expect(throws: Problem.self) {
                try OmniBatch(choices: [(item,day)], filter: PlanFilter(source: .local), store: store)
            }
            #expect(throws: Problem.self) { try batch.selected([UUID()], store: store) }
            #expect(throws: Problem.self) {
                try OmniBatch(choices: [(item,day),(item,day)], filter: PlanFilter(), store: store)
            }
        }
        try await F.isolated([F.row.replacingOccurrences(of: "\"repeating\":false", with: "\"repeating\":true")]) {
            store, _, _ in
            let preview = try make(store)
            #expect(preview.entries.isEmpty)
        }
    }
}
