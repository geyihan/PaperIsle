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
