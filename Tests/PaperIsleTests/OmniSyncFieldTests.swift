import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 字段对照与本机排期冲突")
struct OmniSyncFieldTests {
    private typealias Changes = OmniSyncChanges
    private enum F {
        static let id = "leaf", oldParent = "groupA", newParent = "groupB", history = "leaf.1"
        static let title = "整理书架", privateText = "不应出现在同步对照中的本机备注"
        static let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        static let day = PlanPolicy.calendar.startOfDay(for: start)
        static let tomorrow = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day)
        static let later = PlanPolicy.calendar.date(byAdding: .day, value: 2, to: day)
        static let hour: TimeInterval = 3_600
        static let minutes = PlanCapacitySettings.defaultBlock
        static let oldTag = PlanFacet(id: "before", path: ["待确认"])
        static let newTag = PlanFacet(id: "after", path: ["已确认"])
        static let oldProject = PlanFacet(id: "first", path: ["书店", "整理"])
        static let newProject = PlanFacet(id: "second", path: oldProject.path)

        static func task(_ id: String = id, title: String = title) -> PlanItem {
            PlanItem(title: title, origin: .omniFocus, planned: day, remoteID: id, remotePlan: day, note: privateText)
        }

        static func catalog(_ meta: OmniCatalog.TaskMeta? = nil, planned: Date? = day,
                            parent: String? = nil, rule: OmniRepeatRule? = nil) -> OmniCatalog {
            let state = OmniCatalog.CompletionState(repeating: rule != nil, past: false, modified: nil, recurrence: rule)
            let parentIDs = parent.map { [$0] } ?? []
            var states = [id: state]
            for key in parentIDs { states[key] = .init(repeating: false, past: false, modified: nil) }
            return OmniCatalog(folders: [], projects: [], taskIDs: parentIDs + [id], parents: parent.map { [id: $0] } ?? [:],
                               tags: [], plannedDates: planned.map { [id: $0] } ?? [:], displayOnly: [],
                               completionStates: states, taskMeta: meta.map { [id: $0] }, capabilities: .init(planned: true))
        }
    }

    private func compare(_ old: [PlanItem], _ new: [PlanItem], before: OmniCatalog? = nil,
                         after: OmniCatalog? = nil) throws -> Changes {
        try Changes.make(before: old, beforeCatalog: before, after: new, afterCatalog: after,
                         firstRead: false, at: F.start)
    }

    @Test func flagsEstimatesAndTaskGroupChangesCountOnce() throws {
        let tasks = [F.task()]
        var old = OmniCatalog.TaskMeta(estimatedMinutes: F.minutes)
        old.completedByChildren = false
        var new = OmniCatalog.TaskMeta(deferDate: F.start, flagged: true, sequential: true)
        new.completedByChildren = true
        let changes = try compare(tasks, tasks, before: F.catalog(old), after: F.catalog(new))
        let row = try #require(changes.rows.first)
        #expect(changes.count(.modified) == 1)
        #expect(row.fields == [.flagged, .estimatedMinutes, .deferDate, .sequential, .completedByChildren])
        #expect(row.transitions.count == row.fields.count)
        #expect(row.transitions.allSatisfy { $0.contains("→") })
        #expect(row.detail.contains(PlanTimeModel.formatMinutes(F.minutes)))
        #expect(!String(reflecting: row).contains(F.privateText))
        #expect(!row.scheduleConflict)
    }

    @Test func legacyAndUnsupportedFieldsAreNotMistakenForChanges() throws {
        let tasks = [F.task()]
        var meta = OmniCatalog.TaskMeta(deferDate: F.day, availability: .blocked, sequential: true)
        meta.completedByChildren = true
        let modern = F.catalog(meta)
        #expect(try compare(tasks, tasks, before: F.catalog(), after: modern).rows.isEmpty)
        #expect(try compare(tasks, tasks, before: modern, after: F.catalog()).rows.isEmpty)
        var limited = F.catalog(.init())
        limited.capabilities = .init(deferred: false, sequential: false)
        #expect(try compare(tasks, tasks, before: limited, after: modern).rows.isEmpty)
        #expect(try compare(tasks, tasks, before: modern, after: limited).rows.isEmpty)
    }

    @Test func parentTagRuleAndSameNameProjectChangesShowBothSides() throws {
        let a = F.task(F.oldParent, title: "上架"), b = F.task(F.newParent, title: "盘点")
        var old = F.task()
        old.project = F.oldProject
        old.tags = [F.oldTag]
        var new = old
        new.project = F.newProject
        new.tags = [F.newTag]
        let daily = OmniRepeatRule(), weekly = OmniRepeatRule(frequency: .weekly)
        let result = try compare([a, old], [b, new], before: F.catalog(parent: F.oldParent, rule: daily),
                                 after: F.catalog(parent: F.newParent, rule: weekly))
        let row = try #require(result.rows.first { $0.id == F.id })
        #expect(row.fields == [.project, .tags, .parent, .recurrence])
        #expect(row.previousProject == row.project)
        #expect(row.detail.contains("同名"))
        for text in [a.title, b.title, F.oldTag.fullName, F.newTag.fullName, daily.summary, weekly.summary] {
            #expect(row.transitions.contains { $0.contains(text) })
        }
        #expect(!row.detail.contains(F.oldParent))
        #expect(!row.detail.contains(F.newParent))
    }

    @Test func sameNameParentAndTagReplacementsAreNotRenamesOrReorders() throws {
        let a = F.task(F.oldParent), b = F.task(F.newParent)
        var old = F.task()
        old.tags = [F.oldTag]
        var new = old
        new.tags = [PlanFacet(id: F.newTag.id, path: F.oldTag.path)]
        let result = try compare([a, old], [b, new], before: F.catalog(parent: F.oldParent),
                                 after: F.catalog(parent: F.newParent))
        let row = try #require(result.rows.first { $0.id == F.id })
        #expect(row.fields == [.tags, .parent])
        #expect(row.transitions.allSatisfy { $0.contains("同名") })
    }

    @Test @MainActor func committedReadRetainsPreMergeScheduleEvidence() async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        let store = PlanStore(home: home)
        func snapshot(_ date: Date) -> OmniSnapshot {
            let item = OmniPlanRecord(id: F.id, title: F.title, project: nil, tags: [], planned: date,
                                      due: nil, completed: nil, status: .open)
            return OmniSnapshot(items: [item], catalog: F.catalog(planned: date))
        }
        let local = try #require(F.tomorrow), external = try #require(F.later)
        try store.mergeSnapshot(snapshot(F.day), links: [])
        let initial = try #require(store.items.first)
        var moved = initial
        moved.planned = local
        moved.note = F.privateText
        try store.save(moved, replacing: initial, reason: F.privateText)
        try store.mergeSnapshot(snapshot(external), links: [])
        await store.syncActivity.waitForComparison()
        let row = try #require(store.syncActivity.state.lastChanges?.changes.rows.first)
        #expect(row.scheduleConflict)
        #expect(row.fields == [.planned])
        #expect(row.transitions.contains { $0.contains(local.formatted(Desktop.dateFormat.year())) })
        #expect(!String(reflecting: row).contains(F.privateText))
        #expect(store.items.first?.remotePlan == external)
        #expect(store.items.first?.note == F.privateText)
        try store.mergeSnapshot(snapshot(external), links: [])
        await store.syncActivity.waitForComparison()
        #expect(store.syncActivity.state.latest?.changes.rows.isEmpty == true)
    }

    @Test func clearedDatesAndSameDayTimeChangesUseSharedDayPrecision() throws {
        var old = F.task()
        old.planned = nil
        var new = old
        new.remotePlan = F.tomorrow
        let cleared = try #require(try compare([old], [new]).rows.first)
        #expect(cleared.scheduleConflict)
        #expect(cleared.detail.contains("未排期"))
        old.planned = F.tomorrow
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        new.remotePlan = nil
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        let removed = try compare([old], [new], before: F.catalog(), after: F.catalog(planned: nil))
        #expect(removed.rows.first?.scheduleConflict == true)
        let later = F.day.addingTimeInterval(F.hour)
        let timeOnly = try compare([old], [old], before: F.catalog(), after: F.catalog(planned: later))
        #expect(timeOnly.rows.first?.scheduleConflict == false)
        old.remotePlan = nil
        new.remotePlan = F.later
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        let added = try compare([old], [new], before: F.catalog(planned: nil), after: F.catalog(planned: F.later))
        #expect(added.rows.first?.scheduleConflict == true)
    }

    @Test func replacementRecoveryAndRecurringHistoryCannotInheritConflicts() throws {
        var old = F.task()
        old.planned = F.tomorrow
        var new = old
        new.remotePlan = F.later
        new.reviewID = UUID()
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        new.reviewID = nil
        old.missing = true
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        old.missing = false
        new.id = UUID()
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
        new.id = old.id
        let past = F.task(F.history)
        let child = try compare([past, old], [past, new], before: F.catalog(parent: F.history),
                                after: F.catalog(planned: F.later, parent: F.history))
        #expect(child.rows.first?.scheduleConflict == false)
        old.remoteID = F.history
        new.remoteID = F.history
        #expect(try compare([old], [new]).rows.first?.scheduleConflict == false)
    }

    @Test func invalidMetadataTagsAndMissingParentsRejectPartialComparison() throws {
        let item = F.task(), tasks = [item]
        let old = F.catalog(.init())
        for meta in [OmniCatalog.TaskMeta(estimatedMinutes: .max), .init(deferDate: Date(timeIntervalSince1970: .nan))] {
            #expect(throws: Problem.self) { try compare(tasks, tasks, before: old, after: F.catalog(meta)) }
        }
        var bad = item
        bad.tags = [F.newTag, F.newTag]
        #expect(throws: Problem.self) { try compare(tasks, [bad]) }
        bad.tags = [PlanFacet(id: F.newTag.id, path: [""])]
        #expect(throws: Problem.self) { try compare(tasks, [bad]) }
        #expect(throws: Problem.self) { try compare(tasks, tasks, before: old, after: F.catalog(parent: F.oldParent)) }
    }
}
