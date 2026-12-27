import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@MainActor @Suite("晨晚规划与收件箱分拣")
struct OmniRoutineTests {
    typealias F = OmniActionFixture

    @Test func oneDecisionForOverdueFlag() async throws {
        let flagged = F.row.replacingOccurrences(of: #""flagged":false"#, with: #""flagged":true"#)
        try await F.isolated([flagged]) { store, _, item in
            let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: F.start))
            let old = try DayRoutineModel.carryover(in: store.items, today: tomorrow, catalog: store.catalog,
                preferences: store.preferences, filter: PlanFilter())
            let new = try DayRoutineModel.morningSuggestions(in: store.items, today: tomorrow, catalog: store.catalog,
                preferences: store.preferences, filter: PlanFilter())
            #expect(old == [item] && new.isEmpty)
            let timeline = try DayRoutineModel.morning(in: store.items, today: tomorrow, catalog: store.catalog,
                preferences: store.preferences, filter: PlanFilter(), timeline: true)
            #expect(timeline.carryover == old && timeline.suggestions.first?.item == item)
        }
    }

    @Test func onlyTheConfirmedStatusIsSent() async throws {
        try await F.isolated { store, sync, item in
            let request = OmniEveningCompletion(item: item, version: store.generation, day: F.start, filter: .init())
            let draft = try request.draft(store: store)
            let completed = F.row.replacingOccurrences(of: #""status":"open""#, with: #""status":"completed""#)
                .replacingOccurrences(of: #""completed":null"#, with: #""completed":1800000000000"#)
            let writer = OmniTaskWriter { bytes in
                let change = try JSONDecoder.routine.decode(OmniTaskChange.self, from: bytes)
                var before = change.before
                before?.completed = true
                guard before?.matches(change.after) == true, change.note == nil,
                      change.expectedModified == F.revision else { throw PlanPolicy.invalid }
                return Data(#"{"id":"item"}"#.utf8)
            }
            let outcome = try await OmniWriteback().apply(draft, store: store, sync: sync,
                preferences: { F.enabled }, writer: writer, reader: F.reader([completed]), links: { [] })
            guard case .saved(let done) = outcome else { throw PlanPolicy.invalid }
            #expect(done.status == .done && !sync.requiresRefresh)
            #expect(throws: Problem.self) { try request.draft(store: store) }
        }
    }

    @Test func refuseHiddenOrStaleTask() async throws {
        try await F.isolated { store, _, item in
            let hidden = OmniEveningCompletion(item: item, version: store.generation, day: F.start,
                                               filter: .init(source: .local))
            let other = OmniEveningCompletion(item: item, version: store.generation, day: PlanPolicy.earliest,
                                              filter: .init())
            #expect(throws: Problem.self) { try hidden.draft(store: store) }
            #expect(throws: Problem.self) { try other.draft(store: store) }
            var invalid = try OmniEveningCompletion(item: item, version: store.generation, day: F.start,
                                                    filter: .init()).draft(store: store)
            invalid.routineRevision = F.revision - 1
            #expect(throws: Problem.self) { try invalid.change() }
        }
    }

    @Test func inboxOnlyUsesVisibleUnchangedRows() async throws {
        try await F.isolated([F.row, F.second]) { store, _, item in
            let one = try OmniInboxQueue(visible: [item], version: store.generation, store: store)
            #expect(one.count == 1)
            #expect(throws: Problem.self) { try one.draft(at: 1, store: store) }
            #expect(throws: Problem.self) {
                try OmniInboxQueue(visible: [item, item], version: store.generation, store: store)
            }
            let second = try #require(store.items.first(where: { $0.remoteID == "second" }))
            let both = try OmniInboxQueue(visible: [item, second], version: store.generation, store: store)
            var first = try both.draft(at: 0, store: store)
            first.values.title = "已分拣"
            #expect(try first.change().expectedModified == F.revision)
            let saved = F.row.replacingOccurrences(of: "测试", with: "已分拣")
            try store.mergeSnapshot(try await F.reader([saved, F.second]).readSnapshot(), links: [])
            #expect(try both.draft(at: 1, store: store).id == "second")
            #expect(throws: Problem.self) { try both.draft(at: 0, store: store) }
            let changed = F.second.replacingOccurrences(of: "1800000000000", with: "1800000001000")
            try store.mergeSnapshot(try await F.reader([saved, changed]).readSnapshot(), links: [])
            #expect(throws: Problem.self) { try both.draft(at: 1, store: store) }
        }
    }

    @Test func groupAndSeriesAreNotOrdinaryInboxRows() async throws {
        let child = F.second.replacingOccurrences(of: #""parentID":null"#, with: #""parentID":"item""#)
        let series = F.row.replacingOccurrences(of: #""repeating":false"#, with: #""repeating":true"#)
        for rows in [[F.row,child], [series]] {
            try await F.isolated(rows) { store, _, item in
                #expect(throws: Problem.self) {
                    try OmniInboxQueue(visible: store.items, version: store.generation, store: store)
                }
                let request = OmniEveningCompletion(item: item, version: store.generation, day: F.start, filter: .init())
                #expect(throws: Problem.self) { try request.draft(store: store) }
            }
        }
    }
}

private extension JSONDecoder {
    static var routine: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

struct ExecutionQueueTests {
    @Test func onlySkippedRowsAndNoReplay() throws {
        let start = UUID(), committed = UUID()
        var q = ExecutionQueue(count: 3, version: start)
        let first = q.token
        try q.finish(.skipped, token: first)
        #expect(q.current == 1 && q.version == start)
        #expect(throws: Problem.self) { try q.finish(.saved(committed), token: first) }
        #expect(throws: Problem.self) { try q.revisit() }
        try q.finish(.saved(committed), token: q.token)
        try q.finish(.skipped, token: q.token)
        #expect(q.current == nil && q.skipped == [0, 2] && q.verified == 1)
        try q.revisit()
        #expect(q.current == 0 && q.version == committed && q.remaining == 2)
        #expect(throws: Problem.self) { try q.finish(.skipped, token: first) }
        try q.finish(.saved(UUID()), token: q.token)
        #expect(q.current == 2 && q.remaining == 1)
        try q.finish(.unknown, token: q.token)
        #expect(q.stopped && q.current == nil && q.verified == 2 && q.remaining == 1)
        #expect(throws: Problem.self) { try q.revisit() }
    }

    @Test func unknownBlocksPreviouslySkippedAndInvalidCounts() throws {
        var q = ExecutionQueue(count: 2, version: UUID())
        try q.finish(.skipped, token: q.token)
        try q.finish(.unknown, token: q.token)
        #expect(throws: Problem.self) { try q.revisit() }
        for count in [Int.min, 0, Int.max] {
            #expect(ExecutionQueue(count: count, version: UUID()).stopped)
        }
    }
}

@MainActor struct ExecutionBatchTests {
    typealias F = OmniActionFixture
    @Test func multilineAndLimits() throws {
        #expect(try ExecutionBatch.parse(" 甲 \r\n\n乙") == ["甲", "乙"])
        for bad in [" \n", "甲\n 甲", String(repeating: "a", count: PlanPolicy.maxTitle + 1),
                    (0...OmniBatch.Policy.limit).map(String.init).joined(separator: "\n")] {
            #expect(throws: Problem.self) { try ExecutionBatch.parse(bad) }
        }
    }

    @Test func partialSuccessDoesNotReplaceNextSelection() async throws {
        try await F.isolated([F.row, F.second]) { store, sync, _ in
            let list = try ExecutionBatch.List(store: store, customer: nil)
            #expect(throws: Problem.self) { try ExecutionBatch.List(store: store, customer: .init(folderID: "missing")) }
            let batch = try ExecutionBatch(list: list, mode: .complete, selection: Set(list.rows.map(\.id)), input: "")
            #expect(batch.count == 2)
            let draft = try batch.draft(at: 0, version: batch.version, store: store)
            try batch.check(draft.values, original: draft.before)
            var edited = draft.values
            edited.title = "意外改名"
            #expect(throws: Problem.self) { try batch.check(edited, original: draft.before) }
            let id = try #require(draft.id)
            let completed = (id == "item" ? F.row : F.second)
                .replacingOccurrences(of: #""status":"open""#, with: #""status":"completed""#)
                .replacingOccurrences(of: #""completed":null"#, with: #""completed":1800000000000"#)
            let changed = (id == "item" ? F.second : F.row).replacingOccurrences(of:"1800000000000", with:"1800000001000")
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { F.enabled },
                writer: OmniTaskWriter { _ in try JSONEncoder().encode(["id":id]) },
                reader: F.reader([completed, changed]), links: { [] })
            guard case .saved(let done) = result else { throw PlanPolicy.invalid }
            #expect(done.status == .done)
            #expect(throws: Problem.self) { try batch.draft(at: 1, version: store.generation, store: store) }
            let newList = try ExecutionBatch.List(store: store, customer: nil)
            let reopen = try ExecutionBatch(list: newList, mode: .reopen, selection: [done.id], input: "")
            let next = try reopen.draft(at: 0, version: reopen.version, store: store)
            #expect(try next.change().after.completed == false)
            #expect(throws: Problem.self) { try ExecutionBatch(list: newList, mode: .complete, selection: [done.id], input: "") }
        }
    }

    @Test func createAndRefuseSeriesGroupAndClosedAncestor() async throws {
        let group = F.row.replacingOccurrences(of: #""status":"open""#, with: #""status":"completed""#)
        let child = F.second.replacingOccurrences(of: #""parentID":null"#, with: #""parentID":"item""#)
        let series = F.row.replacingOccurrences(of: #""repeating":false"#, with: #""repeating":true"#)
        for rows in [[group, child], [series]] {
            try await F.isolated(rows) { store, _, _ in
                let list = try ExecutionBatch.List(store: store, customer: nil)
                #expect(list.rows.isEmpty)
                let batch = try ExecutionBatch(list: list, mode: .create, selection: [], input: "甲\n乙")
                let draft = try batch.draft(at: 1, version: batch.version, store: store)
                #expect(try draft.change().after.title == "乙")
                var illegal = draft.values
                illegal.projectID = "outside"
                #expect(throws: Problem.self) { try batch.check(illegal, original: nil) }
            }
        }
    }
}

extension ExecutionBatchTests {
    @Test func wrongReadbackDoesNotReplaceArchive() async throws {
        try await F.isolated { store, sync, item in
            let list = try ExecutionBatch.List(store: store, customer: nil)
            let batch = try ExecutionBatch(list: list, mode: .complete, selection: [item.id], input: "")
            let draft = try batch.draft(at: 0, version: list.version, store: store)
            let result = try await OmniWriteback().apply(draft, store: store, sync: sync, preferences: { F.enabled },
                writer: OmniTaskWriter { _ in Data(#"{"id":"item"}"#.utf8) },
                reader: F.reader([F.row.replacingOccurrences(of: "测试", with: "意外修改")]), links: { [] })
            guard case .needsRefresh = result else { throw PlanPolicy.invalid }
            #expect(sync.requiresRefresh)
            #expect(store.generation == list.version && store.items == [item])
            try store.checkRevision(list.version)
        }
    }

    @Test func reusedExternalIDAndUnchangedRevisionCannotChangeSelectedTitle() async throws {
        try await F.isolated { store, _, item in
            let queue = try OmniInboxQueue(visible: [item], version: store.generation, store: store)
            let reader = F.reader([F.row.replacingOccurrences(of: "测试", with: "另一项")])
            try store.mergeSnapshot(try await reader.readSnapshot(), links: [])
            #expect(throws: Problem.self) { try queue.draft(at: 0, store: store, revision: store.generation) }
        }
    }
}
