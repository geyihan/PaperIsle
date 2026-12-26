import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("重复任务周快照与跟进")
struct WeekOccurrenceTests {
    private typealias Object = [String: Any]
    private enum Fixture {
        static let first = "2026-12-07"
        static let source = "cycle", prior = "cycle.0", second = "cycle.1"
        static let title = "每日巡检", note = "只属于本机的备注"
        static let schema = "schema", items = "items", reviewID = "reviewID", remoteID = "remoteID"
    }

    private func isolated(_ test: (PlanStore, URL, Date, Date, Date) throws -> Void) throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let week = try WeekPolicy.decode(Fixture.first)
        let last = try #require(PlanFilter(focus: week).dates.last)
        let next = try #require(WeekPolicy.shift(week, by: WeekPolicy.next))
        let store = PlanStore(home: home)
        try store.mergeSnapshot(snapshot(last), links: [])
        try test(store, home, week, last, next)
    }

    private func snapshot(_ planned: Date, history: [String: Date] = [:],
                          status: TaskLinkStatus = .open) -> OmniSnapshot {
        let records = (history.keys.sorted() + [Fixture.source]).map { id in
            OmniPlanRecord(id: id, title: Fixture.title, project: nil, tags: [],
                           planned: history[id] ?? planned, due: nil, completed: history[id],
                           status: history[id] == nil ? status : .completed)
        }
        let states = records.map { row in
            (row.id, OmniCatalog.CompletionState(repeating: true, past: row.completed != nil, modified: nil))
        }
        var days = history
        days[Fixture.source] = planned
        return OmniSnapshot(items: records, catalog: OmniCatalog(
            folders: [], projects: [], taskIDs: records.map(\.id), parents: [:], tags: [],
            plannedDates: days, displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: states)))
    }

    private func row(_ store: PlanStore, week: Date) throws -> WeekFollowUp.Row {
        let saved = try #require(store.weeks.first { $0.start == week })
        let result = try WeekFollowUp(week: saved, items: store.items)
        return try #require(result.rows.first)
    }

    @Test("滚动后从原周改期只改历史实例，下一次取消不会更改原周跟进")
    func followOriginalAfterAdvance() throws {
        try isolated { store, home, week, sunday, monday in
            try store.saveWeek(start: week, notes: .init(), version: store.generation)
            let saved = store.weeks, stale = try row(store, week: week)
            let records = [Fixture.prior: sunday]
            try store.mergeSnapshot(snapshot(monday, history: records), links: [])
            let disk = PlanStore(home: home)
            let follow = try row(disk, week: week)
            #expect(disk.weeks == saved && follow.entry.unfinished)
            #expect(follow.filter == .done && !follow.moved && follow.current?.remoteID == Fixture.prior)
            #expect(throws: Problem.self) {
                try disk.followUpItem(stale, draft: .init(), version: disk.generation)
            }
            let active = try #require(disk.items.first { $0.remoteID == Fixture.source })
            let pending = WeekScheduleDraft(selected: [active.id])
            let past = try disk.followUpItem(follow, draft: pending, version: disk.generation)
            #expect(past.id != active.id && past.reviewIdentity == stale.id)
            #expect(throws: Problem.self) {
                try disk.followUpItem(follow, draft: .init(selected: [past.id]), version: disk.generation)
            }
            var edited = past
            edited.planned = monday
            try disk.save(edited, replacing: past, reason: Fixture.note)
            #expect(disk.items.contains(active))
            try disk.mergeSnapshot(snapshot(monday, history: records, status: .dropped), links: [])
            let final = PlanStore(home: home)
            let result = try row(final, week: week)
            #expect(result.filter == .done && result.moved && result.current?.planned == monday)
            #expect(final.weeks == saved)
            #expect(final.items.first { $0.id == active.id }?.status == .cancelled)
        }
    }

    @Test("两次滚动独立关联，重复回读、历史消失与恢复都不能切换目标")
    func multipleAdvances() throws {
        try isolated { store, home, week, sunday, monday in
            let later = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
            try store.saveWeek(start: week, notes: .init(), version: store.generation)
            try store.mergeSnapshot(snapshot(monday, history: [Fixture.prior: sunday]), links: [])
            try store.saveWeek(start: monday, notes: .init(), version: store.generation)
            let second = try row(store, week: monday)
            let active = try #require(second.current)
            #expect(active.reviewIdentity != active.id)
            #expect(throws: Problem.self) {
                try store.followUpItem(second, draft: .init(selected: [active.id]), version: store.generation)
            }
            let all = snapshot(later, history: [Fixture.prior: sunday, Fixture.second: monday])
            try store.mergeSnapshot(all, links: [])
            let merged = store.items
            try store.mergeSnapshot(all, links: [])
            #expect(store.items == merged)
            try store.mergeSnapshot(snapshot(later, history: [Fixture.second: monday]), links: [])
            #expect(try row(store, week: week).filter == .unavailable)
            try store.mergeSnapshot(all, links: [])
            let reopened = PlanStore(home: home)
            #expect(reopened.items == merged)
            #expect(try row(reopened, week: week).current?.remoteID == Fixture.prior)
            #expect(try row(reopened, week: monday).current?.remoteID == Fixture.second)
            #expect(Set(reopened.items.map(\.reviewIdentity)).count == reopened.items.count)
        }
    }

    @Test("重复实例工时不唯一时保留原档案，唯一匹配后可正常同步")
    func preserveAmbiguousTime() throws {
        try isolated { store, home, _, sunday, monday in
            let prior = try #require(store.items.first)
            var timed = prior
            timed.actualMinutes = 35
            try store.save(timed, replacing: prior)
            let version = store.generation
            let records = [Fixture.prior: sunday, Fixture.second: sunday]
            #expect(throws: Problem.self) {
                try store.mergeSnapshot(snapshot(monday, history: records), links: [])
            }
            #expect(store.generation == version)
            #expect(PlanStore(home: home).items == [timed])
            try store.mergeSnapshot(snapshot(monday, history: [Fixture.prior: sunday]), links: [])
            #expect(store.items.first { $0.remoteID == Fixture.prior }?.actualMinutes == timed.actualMinutes)
            #expect(store.items.first { $0.remoteID == Fixture.source }?.actualMinutes == nil)
        }
    }

    @Test("两个符合条件的历史实例不猜测，保留快照但禁止误改下一次")
    func ambiguousCopies() throws {
        try isolated { store, home, week, sunday, monday in
            try store.saveWeek(start: week, notes: .init(), version: store.generation)
            let records = [Fixture.prior: sunday, Fixture.second: sunday]
            try store.mergeSnapshot(snapshot(monday, history: records), links: [])
            let disk = PlanStore(home: home)
            let result = try row(disk, week: week)
            #expect(result.filter == .unavailable && !result.canEdit)
            #expect(throws: Problem.self) { try disk.followUpItem(result, draft: .init(), version: disk.generation) }
        }
    }

    @Test("旧档有历史时不猜测旧快照，首次新保存的快照能稳定跟进", arguments: [false, true])
    func legacyArchive(previousReview: Bool) throws {
        try isolated { store, home, week, sunday, monday in
            if previousReview { try store.saveWeek(start: week, notes: .init(), version: store.generation) }
            try store.mergeSnapshot(snapshot(monday, history: [Fixture.prior: sunday]), links: [])
            let file = home.appending(path: PlanArchivePolicy.file)
            var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
            let entries = try #require(archive[Fixture.items] as? [Object])
            #expect(archive[Fixture.schema] as? Int == PlanArchivePolicy.reviewSchema)
            archive[Fixture.items] = entries.map { $0.filter { $0.key != Fixture.reviewID } }
            archive[Fixture.schema] = PlanArchivePolicy.schema
            let original = try JSONSerialization.data(withJSONObject: archive)
            try original.write(to: file, options: .atomic)
            let disk = PlanStore(home: home)
            #expect(disk.issue == nil && disk.items == PlanStore(home: home).items)
            #expect(try Data(contentsOf: file) == original)
            let source = try #require(disk.items.first { $0.remoteID == Fixture.source })
            if previousReview {
                #expect(try row(disk, week: week).filter == .unavailable)
                #expect(source.reviewIdentity != source.id)
            } else { #expect(source.reviewIdentity == source.id) }
            try disk.saveWeek(start: monday, notes: .init(), version: disk.generation)
            let reopened = PlanStore(home: home)
            #expect(try row(reopened, week: monday).current == source)
            if previousReview { #expect(try row(reopened, week: week).filter == .unavailable) }
        }
    }

    @Test("标识缺失或冲突拒绝整份存档，禁止非 OmniFocus 任务附加复盘标识")
    func invalidIdentities() throws {
        try isolated { store, home, _, sunday, monday in
            var local = PlanItem(title: Fixture.title)
            local.reviewID = UUID()
            #expect(throws: Problem.self) { try local.validate() }
            try store.mergeSnapshot(snapshot(monday, history: [Fixture.prior: sunday]), links: [])
            let file = home.appending(path: PlanArchivePolicy.file)
            var archive = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
            let entries = try #require(archive[Fixture.items] as? [Object])
            let active = try #require(store.items.first { $0.remoteID == Fixture.source })
            for replacement in [nil, active.reviewIdentity.uuidString] {
                archive[Fixture.items] = entries.map { item in
                    var changed = item
                    if item[Fixture.remoteID] as? String == Fixture.prior { changed[Fixture.reviewID] = replacement }
                    return changed
                }
                let data = try JSONSerialization.data(withJSONObject: archive)
                try data.write(to: file, options: .atomic)
                #expect(PlanStore(home: home).issue != nil)
                #expect(try Data(contentsOf: file) == data)
            }
        }
    }
}
