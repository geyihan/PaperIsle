import Foundation
import IsleCore
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 重复规则提交与回读")
struct OmniRepeatWritebackTests {
    private enum Sample {
        static let id = "check", history = "check.0", title = "检查更新", note = "仅本机排期"
        static let child = id + "-child"
        static let planned = Date(timeIntervalSince1970: 1_800_000_000.75)
        static let due = Date(timeIntervalSince1970: 1_800_086_400)
        static let milliseconds = 1_000.0
        static let weekly = OmniRepeatRule(frequency: .weekly, interval: 2, weekdays: [.mo, .fr], catchUp: true)
        static let monthly = OmniRepeatRule(frequency: .monthly, schedule: .afterCompletion, anchor: .due)
        static let enabled: ExtensionPreferences = {
            var preferences = ExtensionPreferences()
            preferences.set(.omniFocus, enabled: true)
            return preferences
        }()
    }

    private enum Remote {
        case empty, plain, weekly, weeklyWithChild, monthly, unknown, history, done, group

        var rule: OmniRepeatRule? {
            switch self {
            case .weekly, .weeklyWithChild, .history: Sample.weekly
            case .monthly: Sample.monthly
            default: nil
            }
        }

        func snapshot() throws -> Data {
            typealias Row = [String: Any]
            let done = self == .history || self == .done
            var state: Row = ["past": self == .history, "modified": NSNull(), "repeating": rule != nil || self == .unknown]
            if let rule { state["recurrence"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rule)) }
            if self == .unknown {
                state["recurrence"] = ["ruleString": "FREQ=DAILY;COUNT=5", "schedule": "regular",
                                       "anchor": "planned", "catchUp": false] as Row
            }
            let status: TaskLinkStatus = done ? .completed : .open
            var row: Row = ["id": self == .history ? Sample.history : Sample.id, "title": Sample.title,
                            "status": status.rawValue, "completionState": state, "displayOnly": false,
                            "tags": [], "parentID": NSNull(), "project": NSNull(), "completed": NSNull(),
                            "planned": Sample.planned.timeIntervalSince1970 * Sample.milliseconds,
                            "due": Sample.due.timeIntervalSince1970 * Sample.milliseconds]
            if done { row["completed"] = row["due"] }
            var rows = self == .empty ? [] : [row]
            if self == .group || self == .weeklyWithChild {
                var child = row
                child["id"] = Sample.child
                child["parentID"] = Sample.id
                child["completionState"] = ["past": false, "modified": NSNull(), "repeating": self == .group] as Row
                rows.append(child)
            }
            let response: Row = ["folderCount": Int.zero, "folders": [], "projectCount": Int.zero, "projects": [],
                                 "tagCount": Int.zero, "tags": [], "count": rows.count, "items": rows]
            return try JSONSerialization.data(withJSONObject: response)
        }
    }

    @MainActor private final class Driver {
        let store: PlanStore
        let service = OmniWriteback()
        let sync = OmniRefreshController { _ in throw Problem("Unexpected refresh") }
        private let requests = OSAllocatedUnfairLock(initialState: [OmniTaskChange]())
        var writes: [OmniTaskChange] { requests.withLock { $0 } }

        init(home: URL) { store = PlanStore(home: home) }

        func draft(_ target: OmniEditTarget) throws -> OmniEditDraft {
            try OmniEditDraft(target: target, catalog: store.catalog, items: store.items, version: store.generation)
        }

        func send(_ draft: OmniEditDraft, reading result: Remote, receipt: String = Sample.id) async throws -> OmniWriteback.Outcome {
            let writer = OmniTaskWriter { [requests] data in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .millisecondsSince1970
                let request = try decoder.decode(OmniTaskChange.self, from: data)
                requests.withLock { $0.append(request) }
                return try JSONEncoder().encode(["id": receipt])
            }
            let payload = try result.snapshot()
            return try await service.apply(draft, store: store, sync: sync, preferences: { Sample.enabled }, writer: writer,
                                           reader: OmniPlanReader { payload }, links: { [] })
        }
    }

    @Test("普通子项随上级重复，不能直接创建已完成子项，回读保留上级规则")
    func createChildUnderRepeatingParent() async throws {
        try await isolated(.weekly) { driver in
            let parent = try #require(driver.store.items.first)
            var form = try driver.draft(.child(parent))
            form.values.title = Sample.title
            form.values.planned = Sample.planned
            form.values.due = Sample.due
            #expect(form.inheritsRecurrence && form.values.recurrence == nil)
            form.values.completed = true
            await #expect(throws: Problem.self) { try await driver.send(form, reading: .weeklyWithChild) }
            #expect(driver.writes.isEmpty)
            form.values.completed = false
            let outcome = try await driver.send(form, reading: .weeklyWithChild, receipt: Sample.child)
            guard case .saved(let child) = outcome else { throw Problem("子任务未通过回读核对") }
            #expect(child.remoteID == Sample.child && child.status == .todo)
            #expect(driver.store.catalog?.parents[Sample.child] == Sample.id)
            #expect(driver.store.catalog?.completionStates?[Sample.id]?.recurrence == Sample.weekly)
            #expect(driver.store.catalog?.completionStates?[Sample.child]?.repeating == false)
            #expect(driver.writes.count == 1 && !driver.sync.requiresRefresh)
        }
    }

    private func isolated(_ initial: Remote, _ run: (Driver) async throws -> Void) async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let driver = Driver(home: home)
        let bytes = try initial.snapshot()
        try driver.store.mergeSnapshot(try await OmniPlanReader { bytes }.readSnapshot(), links: [])
        try await run(driver)
        #expect(!driver.service.busy)
        let reopened = PlanStore(home: home)
        #expect(reopened.issue == nil && reopened.catalog == driver.store.catalog)
    }

    @Test("新建、替换、停止重复，单次提交并保留本机改期和备注")
    func createChangeAndRemove() async throws {
        try await isolated(.empty) { driver in
            var draft = try driver.draft(.create(project: nil))
            draft.values.title = Sample.title
            draft.values.planned = Sample.planned
            draft.values.due = Sample.due
            for target in [Remote.weekly, .monthly, .plain] {
                draft.values.recurrence = target.rule
                #expect(draft.changed && draft.recurrenceChanged)
                guard case .saved(let saved) = try await driver.send(draft, reading: target) else {
                    throw Problem("未核实重复规则")
                }
                let sent = try #require(driver.writes.last)
                #expect(sent.before == draft.before && sent.after == draft.values)
                #expect(sent.note == nil && sent.after.planned == Sample.planned)
                let state = try #require(driver.store.catalog?.completionStates?[Sample.id])
                #expect(state.recurrence == target.rule && state.repeating == (target.rule != nil))
                if target == .weekly {
                    var local = saved
                    local.planned = Sample.due
                    local.note = Sample.note
                    try driver.store.save(local, replacing: saved, reason: Sample.note)
                } else {
                    #expect(saved.note == Sample.note && saved.planned == PlanPolicy.calendar.startOfDay(for: Sample.due))
                }
                draft = try driver.draft(.edit(try #require(driver.store.items.first)))
                #expect(draft.localDayDiffers && !draft.changed && draft.values.recurrence == target.rule)
            }
            #expect(driver.writes.map(\.after.recurrence) == [Sample.weekly, Sample.monthly, nil])
        }
    }

    @Test("规则不一致或取消后仍有未知规则，不能误报成功")
    func mismatchRequiresReview() async throws {
        for reply in [Remote.weekly, .unknown] {
            try await isolated(.weekly) { driver in
                var draft = try driver.draft(.edit(try #require(driver.store.items.first)))
                draft.values.recurrence = reply == .unknown ? nil : Sample.monthly
                guard case .needsRefresh = try await driver.send(draft, reading: reply) else {
                    throw Problem("未识别回读的规则差异")
                }
                #expect(driver.writes.count == 1)
                #expect(driver.store.catalog?.completionStates?[Sample.id]?.repeating == true)
            }
        }
    }

    @Test("未知规则、历史实例和已完成任务不能改写规则")
    func protectedRules() async throws {
        for initial in [Remote.unknown, .history, .done] {
            try await isolated(initial) { driver in
                var draft = try driver.draft(.edit(try #require(driver.store.items.first)))
                #expect(!draft.canEditRecurrence)
                draft.values.recurrence = Sample.monthly
                await #expect(throws: Problem.self) { try await driver.send(draft, reading: .monthly) }
                #expect(driver.writes.isEmpty)
            }
        }
    }

    @Test("下级存在独立重复任务时不能再给父项设置重复")
    func repeatingChild() async throws {
        try await isolated(.group) { driver in
            let parent = try #require(driver.store.items.first { $0.remoteID == Sample.id })
            var draft = try driver.draft(.edit(parent))
            #expect(draft.hasRepeatingDescendant)
            draft.values.recurrence = Sample.weekly
            await #expect(throws: Problem.self) { try await driver.send(draft, reading: .weekly) }
            #expect(driver.writes.isEmpty)
        }
    }

    @Test("禁止嵌套重复、缺少首次时间和直接创建已完成的重复任务")
    func invalidCreation() async throws {
        try await isolated(.weekly) { driver in
            var draft = try driver.draft(.child(try #require(driver.store.items.first)))
            draft.values.title = Sample.title
            draft.values.planned = Sample.planned
            draft.values.recurrence = Sample.weekly
            #expect(draft.values.parentID == Sample.id)
            await #expect(throws: Problem.self) { try await driver.send(draft, reading: .weekly) }
            draft.values.parentID = nil
            draft.values.planned = nil
            await #expect(throws: Problem.self) { try await driver.send(draft, reading: .weekly) }
            draft.values.planned = Sample.planned
            draft.values.completed = true
            await #expect(throws: Problem.self) { try await driver.send(draft, reading: .weekly) }
            #expect(driver.writes.isEmpty)
        }
    }
}
