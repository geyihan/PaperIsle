import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("本机重复任务的归档与独立执行记录")
struct LocalRepeatStoreTests {
    private typealias Policy = PlanArchivePolicy
    private struct Header: Decodable { let schema: Int }
    private enum Sample {
        static let monday = "2026-12-28"
        static let task = "整理阅读笔记", other = "核对清单", revised = "整理下周材料"
        static let project = "阅读计划", heading = "练习", progress = "完成本期练习"
        static let calendarID = "sample-local-repeat-calendar"
        static let estimate = 30, spent = 12
        static let one = 1, pair = 2, third = 3
        static let schema = "schema", rows = "items"
    }
    private typealias S = Sample

    private func isolated(_ run: @MainActor (PlanStore, Date, URL) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try await run(PlanStore(home: home), WeekPolicy.decode(S.monday), home.appending(path: Policy.file))
    }

    private func schema(_ file: URL) throws -> Int {
        try JSONDecoder().decode(Header.self, from: Data(contentsOf: file)).schema
    }

    private func task(in store: PlanStore, day: Date, title: String = S.task) throws -> PlanItem {
        var draft = PlanItem(title: title, planned: day, project: try .local(S.project), estimatedMinutes: S.estimate)
        draft.localRepeat = LocalRepeat(seriesID: draft.id, frequency: .daily)
        try store.save(draft, replacing: nil)
        return try #require(store.items.first { $0.id == draft.id })
    }

    private func successor(of item: PlanItem, in store: PlanStore) throws -> PlanItem {
        let rule = try #require(item.localRepeat)
        let active = store.items.filter { $0.localRepeat?.seriesID == rule.seriesID && $0.isUnfinished }
        try #require(active.count == S.one)
        let next = try #require(active.first)
        #expect(next.id != item.id && next.reviewIdentity == next.id && next.reviewID == nil)
        #expect(next.localRepeat?.occurrence == rule.occurrence + S.one)
        #expect(next.localRepeat?.skipped == false && next.status == .todo && next.completed == nil)
        #expect(next.planned != nil && next.original == next.planned && next.moves.isEmpty)
        #expect(next.progressLog == nil && next.workLog == nil && next.actualMinutes == nil)
        return next
    }

    @Test("旧计划按需升级，备份逐字节保留，停止后再开启不覆盖首次备份")
    func upgrades() async throws {
        try await isolated { store, day, file in
            let backup = store.reportHome.appending(path: PlanRepeatUpgradeBackup.file)
            try store.save(PlanItem(title: S.task, planned: day), replacing: nil)
            let first = try #require(store.items.first)
            let bytes = try Data(contentsOf: file)
            #expect(try schema(file) == Policy.legacy)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            var enabled = first
            enabled.localRepeat = LocalRepeat(seriesID: first.id, frequency: .weekly)
            try await store.saveFromUI(enabled, replacing: first, version: store.generation)
            #expect(try schema(file) == Policy.repeatSchema)
            #expect(try Data(contentsOf: backup) == bytes)
            let reopened = PlanStore(home: store.reportHome)
            try #require(reopened.issue == nil && reopened.items == [enabled])
            var disabled = first
            disabled.title = S.revised
            try reopened.save(disabled, replacing: enabled)
            #expect(try schema(file) == Policy.legacy)
            try reopened.save(enabled, replacing: disabled)
            let empty = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:])
            try reopened.mergeSnapshot(.init(items: [], catalog: empty), links: [])
            #expect(try schema(file) == Policy.syncedRepeatSchema)
            store.reload()
            try #require(store.issue == nil && store.items == [enabled] && store.catalog != nil)
            try store.clearRemote()
            #expect(try schema(file) == Policy.repeatSchema)
            #expect(try Data(contentsOf: backup) == bytes)
            #expect(PlanStore(home: store.reportHome).items == [enabled])
        }
    }

    @Test("升级备份路径冲突时拒绝写入，重试使用最新原件")
    func backupConflict() async throws {
        try await isolated { store, day, file in
            let backup = store.reportHome.appending(path: PlanRepeatUpgradeBackup.file)
            try store.save(PlanItem(title: S.task, planned: day, project: try .local(S.project)), replacing: nil)
            let first = try #require(store.items.first)
            try store.editHeading(.create(S.heading, member: first.id), for: first,
                                  version: store.generation, omniEnabled: false)
            let version = store.generation, bytes = try Data(contentsOf: file)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            var revised = first
            revised.localRepeat = LocalRepeat(seriesID: first.id, frequency: .daily)
            #expect(throws: Problem.self) { try store.save(revised, replacing: first) }
            #expect(store.generation == version && store.items == [first])
            #expect(try Data(contentsOf: file) == bytes)
            try FileManager.default.removeItem(at: backup)
            try store.save(PlanItem(title: S.other), replacing: nil)
            let latest = try Data(contentsOf: file)
            try store.save(revised, replacing: first)
            #expect(try Data(contentsOf: backup) == latest)
            #expect(try schema(backup) == Policy.headingSchema)
        }
    }

    @Test("连续完成只生成一期，拒绝重放旧输入和重新开启已派生的历史期")
    func completion() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let done = try PlanWorkflow.updating(first, status: .done, now: day)
            try await store.saveFromUI(done, replacing: first)
            let disk = PlanStore(home: store.reportHome)
            try #require(disk.issue == nil && disk.items.count == S.pair)
            let past = try #require(disk.items.first { $0.id == first.id })
            #expect(past.status == .done && past.completed == day)
            let next = try successor(of: first, in: disk)
            #expect(next.planned == PlanPolicy.calendar.date(byAdding: .day, value: S.one, to: day))
            let version = disk.generation, bytes = try Data(contentsOf: file)
            await #expect(throws: Problem.self) { try await disk.saveFromUI(done, replacing: first) }
            #expect(throws: Problem.self) {
                try disk.save(PlanWorkflow.updating(past, status: .todo), replacing: past)
            }
            #expect(disk.generation == version)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test("进展完成的工时只计入原期，新一期保留估时、项目和分节")
    func progressAndWork() async throws {
        try await isolated { store, day, _ in
            let first = try task(in: store, day: day)
            try store.editHeading(.create(S.heading, member: first.id), for: first,
                                  version: store.generation, omniEnabled: false)
            let end = day.addingTimeInterval(TimeInterval(S.spent * PlanWorkPolicy.secondsPerMinute))
            let spent = PlanWorkSession(kind: .manual, spans: [.init(start: day, end: end)])
            let request = PlanProgressRequest(item: first, version: store.generation)
            try store.recordProgress(request, summary: S.progress, next: "", session: spent,
                                     complete: true, omniEnabled: false, now: end)
            let disk = PlanStore(home: store.reportHome)
            let past = try #require(disk.items.first { $0.id == first.id })
            #expect(past.status == .done && past.actualMinutes == S.spent)
            #expect(past.latestProgress?.summary == S.progress && past.latestProgress?.sessionID == spent.id)
            let next = try successor(of: first, in: disk)
            #expect(next.estimatedMinutes == first.estimatedMinutes && next.project == first.project)
            let sections = try #require(disk.preferences.projectHeadings)
            #expect(sections.heading(for: past)?.title == S.heading)
            #expect(sections.heading(for: next)?.id == sections.heading(for: past)?.id)
            #expect(disk.items.reduce(Int.zero) { $0 + $1.actualSeconds } == spent.seconds)
            #expect(throws: Problem.self) {
                try disk.recordWork(spent, for: next, version: disk.generation)
            }
            #expect(PlanStore(home: disk.reportHome).items == disk.items)
        }
    }

    @Test("已有工时的本期不可跳过，不能从统计中静默消失")
    func workedOccurrence() async throws {
        try await isolated { store, day, file in
            var first = PlanItem(title: S.task, planned: day, actualMinutes: S.spent)
            first.localRepeat = LocalRepeat(seriesID: first.id, frequency: .daily)
            try store.save(first, replacing: nil)
            let saved = try #require(store.items.first)
            let bytes = try Data(contentsOf: file)
            #expect(!LocalRepeatEditing.canSkip(saved, original: saved))
            var skipped = try PlanWorkflow.updating(saved, status: .cancelled)
            skipped.localRepeat?.skipped = true
            #expect(throws: Problem.self) { try store.save(skipped, replacing: saved) }
            #expect(try Data(contentsOf: file) == bytes && store.items == [saved])
            try store.save(PlanWorkflow.updating(saved, status: .done, now: day), replacing: saved)
            let next = try successor(of: saved, in: store)
            #expect(next.actualSeconds == .zero)
            #expect(store.items.reduce(Int.zero) { $0 + $1.actualSeconds } == saved.actualSeconds)
        }
    }

    @Test("跳过仅推进一期，修改当前规则只影响未来，普通取消不再生成")
    func skipAndStop() async throws {
        try await isolated { store, day, _ in
            let first = try task(in: store, day: day)
            var skipped = try PlanWorkflow.updating(first, status: .cancelled)
            skipped.localRepeat?.skipped = true
            try store.save(skipped, replacing: first)
            let second = try successor(of: first, in: store)
            var revised = second
            revised.title = S.revised
            revised.localRepeat?.frequency = .weekly
            try store.save(revised, replacing: second)
            let when = try #require(revised.planned)
            try store.save(PlanWorkflow.updating(revised, status: .done, now: when), replacing: revised)
            let third = try successor(of: revised, in: store)
            #expect(third.planned == PlanPolicy.calendar.date(byAdding: .weekOfYear, value: S.one, to: when))
            #expect(third.title == S.revised && third.localRepeat?.frequency == .weekly)
            try store.save(PlanWorkflow.updating(third, status: .cancelled), replacing: third)
            let disk = PlanStore(home: store.reportHome)
            let past = try #require(disk.items.first { $0.id == first.id })
            #expect(past.title == S.task && past.localRepeat?.skipped == true && past.status == .cancelled)
            #expect(past.completed == nil && past.localRepeat?.frequency == .daily)
            #expect(disk.items.count == S.third && !disk.items.contains(where: \.isUnfinished))
        }
    }

    @Test("看板批量完成与生成下一期共同提交，撤回和外部修改均不能留下半批")
    func boardAtomicity() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let second = try task(in: store, day: day, title: S.other)
            let selected = [first, second], version = store.generation
            let bytes = try Data(contentsOf: file), original = store.items
            await #expect(throws: Problem.self) {
                try await store.completeFromBoard(selected, version: version) { throw Policy.stale }
            }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(store.generation == version && store.items == original)
            let peer = PlanStore(home: store.reportHome)
            try await peer.completeFromBoard(selected, version: peer.generation) {}
            let committed = try Data(contentsOf: file)
            await #expect(throws: Problem.self) {
                try await store.completeFromBoard(selected, version: version) {}
            }
            #expect(try Data(contentsOf: file) == committed)
            #expect(store.items == original && store.generation == version)
            store.reload()
            #expect(store.items.count == selected.count * S.pair)
            for item in selected {
                #expect(store.items.first { $0.id == item.id }?.status == .done)
                _ = try successor(of: item, in: store)
            }
        }
    }

    @Test("周复盘保留原执行，撤销只移除本次自动生成的下一期")
    func followUpUndo() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            try store.saveWeek(start: day, notes: .init(), version: store.generation)
            let week = try #require(store.weeks.first)
            let page = try WeekFollowUp(week: week, items: store.items)
            let row = try #require(page.rows.first)
            let undo = try store.toggleFollowUp(row, draft: .init(), version: store.generation)
            let next = try successor(of: first, in: store)
            let updated = try WeekFollowUp(week: week, items: store.items)
            #expect(updated.rows.first?.current?.id == first.id && updated.rows.first?.filter == .done)
            let committed = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init(selected: [next.id])) }
            #expect(try Data(contentsOf: file) == committed)
            try store.undoFollowUp(undo, draft: .init())
            #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init()) }
            let disk = PlanStore(home: store.reportHome)
            #expect(disk.items == [first] && disk.weeks == [week])
        }
    }

    @Test("保存期间本机回执改变时中止派生，重新加载再完成仍只生成一期")
    func receiptChanged() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let done = try PlanWorkflow.updating(first, status: .done, now: day)
            let other = try CompleteAwaitTests.home()
            defer { try? FileManager.default.removeItem(at: other) }
            let key = EntryKey(library: UUID(), document: UUID())
            let pending = TaskLinkStore(home: other)
            try pending.reserve(id: UUID(), key: key, anchor: nil, title: S.other)
            let receipt = TaskLinkArchivePolicy.file
            let replacement = try Data(contentsOf: other.appending(path: receipt))
            let target = store.reportHome.appending(path: receipt)
            let before = try Data(contentsOf: file), version = store.generation
            await #expect(throws: Problem.self) {
                try await store.saveFromUI(done, replacing: first) {
                    try replacement.write(to: target, options: .atomic)
                }
            }
            #expect(store.items == [first] && store.generation == version)
            #expect(try Data(contentsOf: file) == before)
            #expect(try Data(contentsOf: target) == replacement)
            store.reload()
            try #require(store.taskLinks.items == pending.items)
            try await store.saveFromUI(done, replacing: first)
            _ = try successor(of: first, in: PlanStore(home: store.reportHome))
        }
    }

    @Test("新一期已有日历关联回执时，周复盘撤销保留两期任务和原回执")
    func calendarReceiptBlocksUndo() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let week = try WeekSnapshot.capture(items: store.items, start: day, at: day)
            let page = try WeekFollowUp(week: week, items: store.items)
            let row = try #require(page.rows.first)
            let undo = try store.toggleFollowUp(row, draft: .init(), version: store.generation)
            let next = try successor(of: first, in: store)
            let before = try Data(contentsOf: file)
            let calendar = CalendarSyncStore(home: store.reportHome)
            let initial = try calendar.read()
            var receipts = initial.value
            let start = try #require(next.planned)
            let duration = TimeInterval(S.estimate * PlanWorkPolicy.secondsPerMinute)
            let draft = CalendarEventDraft(token: UUID(), calendarID: S.calendarID,
                                           interval: DateInterval(start: start, duration: duration), title: next.title)
            receipts.links[next.reviewIdentity] = CalendarSyncLink(item: next, draft: draft)
            let recorded = try calendar.save(receipts, replacing: initial)
            #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init()) }
            #expect(store.generation == undo.version && store.items.contains(next))
            #expect(try Data(contentsOf: file) == before)
            #expect(try calendar.read() == recorded)
        }
    }

    @Test("父子层级和重复规则互斥，批量入口拒绝暗中修改规则")
    func invalidTransitions() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let child = PlanItem(title: S.other, project: first.project, localParentID: first.id)
            let before = try Data(contentsOf: file), version = store.generation
            #expect(throws: Problem.self) { try store.save(child, replacing: nil) }
            var unscheduled = first
            unscheduled.planned = nil
            #expect(throws: Problem.self) { try store.save(unscheduled, replacing: first, reason: S.revised) }
            var changed = try PlanWorkflow.updating(first, status: .done, now: day)
            changed.localRepeat?.frequency = .weekly
            #expect(throws: Problem.self) { try store.commitBatch([(first, changed, "")], version: version) }
            #expect(store.items == [first] && store.generation == version)
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test("拒绝伪造期次和系列标识，磁盘上重复的活跃期或降级的格式只读保留")
    func forgedSeries() async throws {
        try await isolated { store, day, file in
            let first = try task(in: store, day: day)
            let before = try Data(contentsOf: file), version = store.generation
            var forged = first
            forged.localRepeat = LocalRepeat(seriesID: UUID(), frequency: .daily)
            #expect(throws: Problem.self) { try store.save(forged, replacing: first) }
            forged.localRepeat = LocalRepeat(seriesID: first.id, occurrence: S.pair, frequency: .daily)
            #expect(throws: Problem.self) { try store.save(forged, replacing: first) }
            #expect(store.generation == version)
            #expect(try Data(contentsOf: file) == before)
            forged.id = UUID()
            let valid = try #require(try JSONSerialization.jsonObject(with: before) as? [String: Any])
            var twoOpen = valid, downgraded = valid
            twoOpen[S.rows] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([first, forged]))
            downgraded[S.schema] = Policy.scheduledSchema
            for candidate in [twoOpen, downgraded] {
                let modified = try JSONSerialization.data(withJSONObject: candidate)
                try modified.write(to: file, options: .atomic)
                let disk = PlanStore(home: store.reportHome)
                #expect(disk.issue != nil)
                #expect(throws: Problem.self) { try disk.save(PlanItem(title: S.other), replacing: nil) }
                #expect(try Data(contentsOf: file) == modified)
            }
        }
    }
}
