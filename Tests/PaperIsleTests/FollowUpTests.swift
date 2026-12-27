import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct FollowUpTests {
    typealias F = ActionFixture
    static let rules = ActionRules(waitingTag: F.wait.id)
    static func waiting(_ name: String) -> PlanItem {
        var item = F.item(name)
        item.tags = [F.wait]
        return item
    }
    @Test func civilDatesAndScopedQueue() throws {
        let items = ["unknown", "today", "late", "future", "old"].map(Self.waiting)
        var catalog = F.catalog(items)
        let calendar = PlanPolicy.calendar
        catalog.taskMeta?["late"] = .init(deferDate: calendar.date(byAdding: .day, value: -1, to: F.now))
        catalog.taskMeta?["today"] = .init(deferDate: F.now)
        catalog.taskMeta?["future"] = .init(deferDate: calendar.date(byAdding: .day, value: 1, to: F.now))
        catalog.completionStates?["old"] = .init(repeating: false, past: true, modified: nil)
        let snapshot = try ActionSnapshot(items: items, catalog: catalog, rules: Self.rules, now: F.now)
        let rows = try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: nil, origins: [:])
        #expect(rows.rows.map(\.status) == [.overdue, .today, .unknown, .upcoming])
        #expect(rows.rows.allSatisfy { $0.start == nil })
        #expect(try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: [], origins: [:]).rows.isEmpty)
    }

    @Test func skipWeekendAndRespectLaterEffectiveDeferral() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let friday = try #require(calendar.date(from: .init(year: 2026, month: 3, day: 6, hour: 10)))
        let monday = try #require(calendar.date(from: .init(year: 2026, month: 3, day: 9, hour: 10)))
        let item = Self.waiting("pending")
        var catalog = F.catalog([item])
        func test() throws -> Date? {
            let snapshot = try ActionSnapshot(items: [item], catalog: catalog, rules: Self.rules, now: monday)
            return try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: nil, origins: [:],
                calendar: calendar) { _ in .init(workdays: 1, lastContact: friday) }.rows.first?.next
        }
        #expect(try test() == monday)
        let later = monday.addingTimeInterval(7200)
        catalog.taskMeta?["pending"]?.effectiveDeferDate = later
        #expect(try test() == later)
    }
}

extension FollowUpTests {
    @Test func historyIsolationAndStaleWindow() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var item = Self.waiting("wait-id")
        item.title = "不得持久化的任务标题"
        let key = try FollowUpKey(item, rules: Self.rules)
        func ledger() throws -> FollowUpLedger { try FollowUpLedger(home: home) }
        let stale = try ledger()
        func write(_ change: FollowUpLedger.Change) throws {
            try ledger().write(change, for: key, at: F.now, home: home) {}
        }
        #expect(throws: Problem.self) { try write(.interval(0)) }
        try stale.checkRevision(home: home)
        try write(.interval(3))
        #expect(throws: Problem.self) { try stale.checkRevision(home: home) }
        try write(.created)
        try write(.contacted)
        try write(.replied)
        #expect(throws: Problem.self) { try write(.replied) }
        #expect(try ledger().progress(key).replied)
        #expect(throws: Problem.self) { try stale.write(.clear, for: key, at: F.now, home: home) {} }
        try write(.resumed)
        let saved = try ledger()
        #expect(saved.progress(key).workdays == 3)
        #expect(!saved.progress(key).replied)
        #expect(saved.log(key)?.events.count == 5)
        item.reviewID = UUID()
        #expect(try saved.log(FollowUpKey(item, rules: Self.rules)) == nil)
        let file = home.appending(path: FollowUpLedger.Policy.file)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(item.title))
        try write(.clear)
        #expect(try ledger().log(key) == nil)
    }

    @Test func corruptionDoesNotBlockAwaitRecovery() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: FollowUpLedger.Policy.file)
        let bytes = Data("invalid".utf8)
        try bytes.write(to: file)
        #expect(throws: Problem.self) { try FollowUpLedger(home: home) }
        #expect(try AwaitJournal(home: home).read().pending == nil)
        #expect(try Data(contentsOf: file) == bytes)
    }
}

extension FollowUpTests {
    @Test func incubationKeepsExternalTextOutOfMarkup() throws {
        var item = F.item("incubate")
        item.title = "[外部](https://example.invalid)"
        let draft = try IncubationDraft.make(item)
        #expect(draft.title.contains(item.title))
        #expect(!draft.body.contains(item.title))
        #expect(try draft.body.contains(TaskLinkPolicy.remoteURL("incubate").absoluteString))
        #expect(try IncubationDraft.make(item).id != draft.id)
        for bad in ["", "a\nb", String(repeating: "a", count: PlanPolicy.maxTitle + 1)] {
            item.title = bad
            #expect(throws: (any Error).self) { try IncubationDraft.make(item) }
        }
        item.title = "closed"
        item.status = .done
        #expect(throws: (any Error).self) { try IncubationDraft.make(item) }
    }
}

extension FollowUpTests {
    @Test func closedAncestorsCannotBecomeWaitingThroughTags() throws {
        var parent = F.item("parent")
        let child = Self.waiting("child")
        for status in [PlanStatus.done, .cancelled, .todo] {
            parent.status = status
            let items = [parent, child]
            let catalog = F.catalog(items, parents: ["child":"parent"])
            let snapshot = try ActionSnapshot(items: items, catalog: catalog, rules: Self.rules, now: F.now)
            let queue = try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: nil, origins: [:])
            #expect(queue.rows.count == (status == .todo ? 1 : 0))
        }
    }

    @Test func eventLimitAuthorizationAndCleanup() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let key = try FollowUpKey(Self.waiting("wait"), rules: Self.rules)
        func ledger() throws -> FollowUpLedger { try FollowUpLedger(home: home) }
        #expect(throws: Problem.self) {
            try ledger().write(.contacted, for: key, at: F.now, home: home) { throw OmniSafety.stale }
        }
        #expect(try ledger().log(key) == nil)
        for _ in 0..<FollowUpLedger.Policy.maxEvents {
            try ledger().write(.contacted, for: key, at: F.now, home: home) {}
        }
        #expect(throws: Problem.self) { try ledger().write(.contacted, for: key, at: F.now, home: home) {} }
        let current = try ledger()
        try FollowUpLedger.clear(home: home)
        #expect(try ledger().log(key) == nil)
        #expect(throws: Problem.self) { try current.checkRevision(home: home) }
    }
}

extension FollowUpTests {
    @Test func preparedHistoryHonorsStaleVersionAndPermission() async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let key = try FollowUpKey(Self.waiting("history"), rules: Self.rules)
        let ledger = try FollowUpLedger(home: home)
        let change = try await MaterialReviewPage.background {
            try ledger.prepare(.contacted, for: key, at: F.now)
        }
        #expect(throws: Problem.self) { try change.publish(home: home) { throw OmniSafety.stale } }
        try ledger.write(.replied, for: key, at: F.now, home: home) {}
        #expect(throws: Problem.self) { try change.publish(home: home) {} }
        #expect(try FollowUpLedger(home: home).progress(key).replied)
    }

    @Test func largeQueueAndOutOfRangeCycle() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { Self.waiting("w\($0)") }
        let catalog = F.catalog(rows)
        let snapshot = try ActionSnapshot(items: rows, catalog: catalog, rules: Self.rules, now: F.now)
        let queue = try FollowUpQueue(snapshot: snapshot, catalog: catalog, allowed: nil, origins: [:]) { key in
            .init(workdays: ActionRules.Limits.follow.upperBound, lastContact: key.remote == "w0" ? PlanPolicy.latest : F.now)
        }
        #expect(queue.visible(nil).count == rows.count)
        #expect(queue.visible(.overdue).isEmpty)
        #expect(queue.visible(.unknown).map(\.key.remote) == ["w0"])
        #expect(queue.visible(.upcoming).count == rows.count - 1)
        #expect(queue.visible(.replied).isEmpty)
    }
}
