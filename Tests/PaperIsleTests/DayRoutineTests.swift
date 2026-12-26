import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("每日早规划与晚收尾范围隔离与原子提交")
struct DayRoutineTests {
    private let calendar = PlanPolicy.calendar
    private let today: Date
    private let yesterday: Date
    private let tomorrow: Date

    init() throws {
        today = try WeekPolicy.decode("2026-12-28")
        yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: today))
    }

    private func isolated(_ run: @MainActor (PlanStore) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run { try run(PlanStore(home: root)) }
    }

    @Test("昨日遗留与今日解冻/48h截止/旗标严格遵守客户与工作范围过滤")
    func carryoverAndSuggestionsScope() throws {
        let folderA = OmniCatalog.Folder(id: "fa", name: "客户甲", parentID: nil)
        let folderB = OmniCatalog.Folder(id: "fb", name: "客户乙", parentID: nil)
        let projA = OmniCatalog.Project(id: "pa", name: "交付", folderID: folderA.id)
        let projB = OmniCatalog.Project(id: "pb", name: "维护", folderID: folderB.id)
        let facetA = PlanFacet(id: "pa", path: ["客户甲", "交付"])
        let facetB = PlanFacet(id: "pb", path: ["客户乙", "维护"])

        let carryA = PlanItem(title: "甲昨日遗留", origin: .omniFocus, planned: yesterday, project: facetA,
                              remoteID: "r_carryA", remotePlan: yesterday)
        let carryB = PlanItem(title: "乙昨日遗留", origin: .omniFocus, planned: yesterday, project: facetB,
                              remoteID: "r_carryB", remotePlan: yesterday)
        let thawed = PlanItem(title: "今日解冻项", origin: .omniFocus, project: facetA, remoteID: "r_thaw")
        let due48 = PlanItem(title: "明天截止项", origin: .omniFocus, due: tomorrow, project: facetA, remoteID: "r_due")
        let flagged = PlanItem(title: "旗标项", origin: .omniFocus, project: facetA, remoteID: "r_flag")
        let alreadyToday = PlanItem(title: "已在今日", origin: .omniFocus, planned: today, project: facetA,
                                    remoteID: "r_today", remotePlan: today)

        let items = [carryA, carryB, thawed, due48, flagged, alreadyToday]
        let catalog = OmniCatalog(
            folders: [folderA, folderB], projects: [projA, projB],
            taskIDs: items.compactMap(\.remoteID), parents: [:], tags: [],
            plannedDates: ["r_carryA": yesterday, "r_carryB": yesterday, "r_today": today],
            displayOnly: [],
            completionStates: Dictionary(uniqueKeysWithValues: items.compactMap(\.remoteID).map {
                ($0, OmniCatalog.CompletionState(repeating: false, past: false, modified: nil))
            }),
            taskMeta: [
                "r_carryA": .init(availability: .available),
                "r_carryB": .init(availability: .available),
                "r_thaw": .init(deferDate: today.addingTimeInterval(3600), availability: .available),
                "r_due": .init(availability: .available),
                "r_flag": .init(flagged: true, availability: .available),
                "r_today": .init(flagged: true, availability: .available)
            ]
        )

        var filter = PlanFilter(scope: .day, focus: today)
        filter.customer = OmniCustomerScope(folderID: folderA.id, sources: .omni)

        let carry = try DayRoutineModel.carryover(in: items, today: today, catalog: catalog,
                                                  preferences: .init(), filter: filter, calendar: calendar)
        #expect(carry.map(\.id) == [carryA.id])

        let suggestions = try DayRoutineModel.morningSuggestions(in: items, today: today, catalog: catalog,
                                                                 preferences: .init(), filter: filter, calendar: calendar)
        let map = Dictionary(uniqueKeysWithValues: suggestions.map { ($0.id, $0.tags) })
        #expect(map[thawed.id] == [.deferredToday])
        #expect(map[due48.id] == [.dueSoon])
        #expect(map[flagged.id] == [.flagged])
        #expect(map[alreadyToday.id] == nil)
    }

    @Test("早规划/晚收尾批量提交保持原子性，遇截止冲突整体拒绝不产生部分写入")
    func atomicBatchCommit() async throws {
        try await isolated { store in
            let ok = PlanItem(title: "可顺延", planned: yesterday, due: tomorrow)
            let tight = PlanItem(title: "昨天截止", planned: yesterday, due: yesterday)
            try store.save(ok, replacing: nil)
            try store.save(tight, replacing: nil)
            let savedOK = try #require(store.items.first { $0.id == ok.id })
            let savedTight = try #require(store.items.first { $0.id == tight.id })

            var movedOK = savedOK; movedOK.planned = today
            var badTight = savedTight; badTight.planned = today

            #expect(throws: Problem.self) {
                try store.commitBatch([(savedOK, movedOK, "每日规划"), (savedTight, badTight, "每日规划")],
                                      version: store.generation)
            }
            // Verify rollback: ok was NOT moved either.
            #expect(store.items.first { $0.id == ok.id }?.planned == yesterday)

            // Valid single-item batch succeeds cleanly.
            try store.commitBatch([(savedOK, movedOK, "每日规划")], version: store.generation)
            #expect(store.items.first { $0.id == ok.id }?.planned == today)
        }
    }
}
