import Foundation
import Testing
import os
@testable import PaperIsle

@MainActor
@Suite("Apple 日历回流冲突和分段工时")
struct CalendarReceive93Tests {
    private typealias Feed = CalendarBusyFeed
    private enum Sample {
        static let calendar = "test"
        static let date = "2026-12-28"
        static let title = "章节练习"
        static let early = PlanClock(hour: 9, minute: 0)
        static let between = PlanClock(hour: 9, minute: 30)
        static let target = PlanClock(hour: 10, minute: 0)
        static let end = PlanClock(hour: 10, minute: 30)
        static let late = PlanClock(hour: 11, minute: 0)
        static let minutes = 30, recorded = 18
        static let source = "sourceTask"
        static let tail: TimeInterval = 30
        static let duration = TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute
        static let available: CalendarReceiveReview.Query = { _ in .init(status: .ready) }
    }
    private typealias F = Sample

    /// Preseed receipts independently of the simulated live times. No other EventKit
    /// operation is allowed for a receive, even after an explicit conflict resolution.
    private struct Reader: CalendarEventTransport {
        let live: [String: CalendarEventRecord]
        func lookup(_ record: CalendarEventRecord) throws -> CalendarEventRecord? { live[record.eventID] }
        func recover(token: UUID, calendarID: String, interval: DateInterval,
                     titleHash: String) throws -> CalendarEventRecord? { throw CalendarSyncError.stale }
        func save(_ draft: CalendarEventDraft, replacing expected: CalendarEventRecord?,
                  authorize: () throws -> Void) throws -> CalendarEventRecord {
            Issue.record("日历回流意外触发写入")
            throw CalendarSyncError.stale
        }
        func remove(_ expected: CalendarEventRecord, authorize: () throws -> Void) throws { throw CalendarSyncError.stale }
        func createCalendar(name: String, accountID: String, authorize: () throws -> Void) throws -> String {
            throw CalendarSyncError.stale
        }
    }

    private func task(_ clock: PlanClock, second: PlanClock? = nil, pinned: Bool = false) throws -> PlanItem {
        let day = try WeekPolicy.decode(F.date)
        var item = PlanItem(title: F.title, planned: day, plannedClock: clock,
                            estimatedMinutes: F.minutes, actualMinutes: F.recorded)
        if let second {
            item.estimatedMinutes = F.minutes + F.minutes
            try item.setScheduleParts([.init(day: day, clock: clock, minutes: F.minutes, schedulePinned: pinned ? true : nil),
                                       .init(day: day, clock: second, minutes: F.minutes)])
        } else if pinned { item.schedulePinned = true }
        return item
    }

    private func run(_ items: [PlanItem], changed: Set<UUID>, query: @escaping CalendarReceiveReview.Query = F.available,
                     verify: @MainActor (CalendarSyncController, PlanStore, CalendarSyncStore) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let workspace = Workspace(files: WorkspaceFiles(home: home))
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = try Feed.apply([F.calendar: CalendarIntegration.UI.defaultHex], replacing: Feed.settings(in: defaults), in: defaults)
        let store = CalendarSyncStore(home: home)
        var archive = CalendarSyncArchive(config: .init(enabled: true, automatic: true, defaultCalendarID: F.calendar),
                                          grant: settings.grant)
        var live = [String: CalendarEventRecord]()
        let day = try WeekPolicy.decode(F.date)
        let target = DateInterval(start: try #require(F.target.exactDate(on: day)), duration: F.duration)
        for item in items {
            try workspace.plans.save(item, replacing: nil)
            let interval = try #require(try CalendarTaskMove.interval(for: item, catalog: nil, settings: .init()))
            let draft = CalendarEventDraft(token: UUID(), calendarID: F.calendar, interval: interval, title: CalendarSyncPolicy.busyTitle)
            var link = CalendarSyncLink(item: item, draft: draft)
            let id = UUID().uuidString
            try link.adopt(.init(token: draft.token, eventID: id, calendarID: F.calendar, interval: interval, titleHash: draft.titleHash))
            archive.links[item.reviewIdentity] = link
            live[id] = .init(token: draft.token, eventID: id, calendarID: F.calendar,
                             interval: changed.contains(item.id) ? target : interval, titleHash: draft.titleHash)
        }
        try store.save(archive, replacing: store.read())
        let controller = CalendarSyncController(model: workspace, events: Reader(live: live), settings: { settings },
            readable: { true }, sources: { [.init(id: F.calendar, label: F.calendar, writable: true)] },
            live: false, readBusy: query)
        controller.start()
        controller.runAutomatic()
        await controller.waitForIdle()
        try await verify(controller, workspace.plans, store)
    }

    @Test("自动回流不得覆盖另一任务的后续段，明确保留重叠时仅更新首段且重复同步不计时")
    func overlap() async throws {
        var item = try task(F.early, second: F.late)
        let other = try task(F.early, second: F.target)
        let start = try #require(item.planned)
        item.actualMinutes = nil
        let end = start.addingTimeInterval(TimeInterval(F.recorded) * GanttSlotPlan.secondsPerMinute)
        try item.recordWork(.init(kind: .manual, spans: [.init(start: start, end: end)]))
        try await run([item, other], changed: [item.id]) { controller, plans, store in
            let row = try #require(controller.rows.first { $0.id == item.reviewIdentity })
            #expect(row.state == .conflict && row.canUseCalendar && controller.status == .review(1))
            guard case let .overlap(interval, nil, meetings) = row.receiveReview?.reason else {
                Issue.record("缺少时段冲突提示"); return
            }
            #expect(interval == row.remote && meetings.isEmpty)
            #expect(plans.items.first { $0.id == item.id }?.plannedClock == F.early)
            let links = try store.read().value.links
            let revision = controller.receiptRevision
            controller.preview()
            await controller.waitForIdle()
            #expect(controller.receiptRevision == revision)
            controller.resolve(row, action: .useCalendar)
            await controller.waitForIdle()
            #expect(controller.receiptRevision != revision)
            let accepted = controller.receiptRevision
            controller.runAutomatic()
            await controller.waitForIdle()
            #expect(controller.status == .current)
            #expect(controller.receiptRevision == accepted)
            let task = try #require(plans.items.first { $0.id == item.id })
            #expect(task.plannedClock == F.target && task.actualMinutes == F.recorded)
            #expect(task.scheduleParts?.first?.id == item.scheduleParts?.first?.id)
            #expect(task.scheduleParts?.last == item.scheduleParts?.last)
            #expect(task.scheduledPartMinutes == item.scheduledPartMinutes && task.workLog == item.workLog)
            #expect(task.actualSeconds == F.recorded * PlanWorkPolicy.secondsPerMinute)
            let current = try store.read().value.links
            #expect(current.count == links.count && current[item.id]?.eventID == links[item.id]?.eventID)
            #expect(current[item.id]?.interval == row.remote && current[other.id] == links[other.id])
        }
    }

    @Test("日历改到同一空档的两个事件全部待核对，避免先处理者抢占时间")
    func peers() async throws {
        let items = try [task(F.early), task(F.late)]
        try await run(items, changed: Set(items.map(\.id))) { controller, plans, _ in
            #expect(controller.status == .review(items.count))
            for row in controller.rows {
                guard case let .overlap(nil, incoming, _) = row.receiveReview?.reason else {
                    Issue.record("缺少同批冲突"); return
                }
                #expect(incoming == row.remote)
            }
            #expect(plans.items.allSatisfy { $0.plannedClock != F.target })
        }
    }

    @Test("恢复来源时刻时核对秒级尾差，会议、相邻任务、同批回流及提交前重查口径相同", arguments: [false, true])
    func restoredSeconds(peer: Bool) throws {
        let day = try WeekPolicy.decode(F.date)
        let target = DateInterval(start: try #require(F.target.exactDate(on: day)), duration: F.duration)
        let tail = DateInterval(start: target.end, duration: F.tail)
        let item = PlanItem(title: F.title, origin: .omniFocus, planned: day, original: day,
                            remoteID: F.source, remotePlan: day, plannedClock: F.early, actualMinutes: F.recorded)
        let other = try task(peer ? F.late : F.end)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [F.source], parents: [:], tags: [],
            plannedDates: [F.source: target.start.addingTimeInterval(F.tail)], displayOnly: [],
            completionStates: [F.source: .init(repeating: false, past: false, modified: nil)],
            taskMeta: [F.source: .init(estimatedMinutes: F.minutes)])
        let config = CalendarSyncConfig(enabled: true, origins: [.local, .omniFocus], defaultCalendarID: F.calendar)
        let input = CalendarSyncInput(items: [item, other], preferences: .init(), catalog: catalog, omniEnabled: true,
                                      config: config, dependencies: [])
        let projection = try input.projection()
        func decision(_ task: PlanItem, to interval: DateInterval) throws -> CalendarSyncDecision {
            let candidate = try #require(projection.tasks[task.reviewIdentity])
            let draft = CalendarEventDraft(token: UUID(), calendarID: F.calendar,
                                           interval: try #require(candidate.interval), title: CalendarSyncPolicy.busyTitle)
            var link = CalendarSyncLink(item: task, draft: draft)
            let id = UUID().uuidString
            try link.adopt(.init(token: draft.token, eventID: id, calendarID: F.calendar,
                                 interval: draft.interval, titleHash: draft.titleHash))
            let live = CalendarEventRecord(token: draft.token, eventID: id, calendarID: F.calendar,
                                           interval: interval, titleHash: draft.titleHash)
            let archive = CalendarSyncArchive(config: config, links: [task.reviewIdentity: link])
            return try #require(try CalendarSyncDecision.inspect(candidate, archive: archive, events: Reader(live: [id: live])))
        }
        let restored = try decision(item, to: target)
        var entries = [restored]
        if peer { entries.append(try decision(other, to: DateInterval(start: target.end, duration: F.duration))) }
        let meeting: CalendarReceiveReview.Query = { range in
            guard range.end >= tail.end else { return .init(status: .ready) }
            return .init(status: .ready, spans: [.init(start: tail.start, end: tail.end, isAllDay: false)])
        }
        try CalendarReceiveReview.inspect(&entries, input: input, query: meeting, checkAccess: {})
        let first = try #require(entries.first)
        #expect(first.row.remote == target && first.row.receiveReservation?.end == tail.end)
        #expect(first.row.state == .conflict && first.row.canUseCalendar)
        guard case let .overlap(task, incoming, meetings) = first.row.receiveReview?.reason else {
            Issue.record("未识别恢复来源时刻的秒级尾差"); return
        }
        #expect(task == (peer ? nil : tail) && incoming == (peer ? tail : nil) && meetings == [tail])
        if peer {
            guard case let .overlap(_, collision, _) = entries.last?.row.receiveReview?.reason else {
                Issue.record("同批相邻日程未拦截"); return
            }
            #expect(collision == tail)
        }
        try CalendarReceiveReview.recheck(first, query: meeting)
        #expect(throws: (any Error).self) { try CalendarReceiveReview.recheck(first, query: F.available) }
        var clear = [restored]
        try CalendarReceiveReview.inspect(&clear, input: input, query: F.available, checkAccess: {})
        let prior = try #require(clear.first)
        if peer { #expect(prior.row.state == .receive) }
        #expect(throws: (any Error).self) { try CalendarReceiveReview.recheck(prior, query: meeting) }
    }

    @Test("固定首段或整项不允许自动或手动接收改期", arguments: [false, true])
    func pinned(split: Bool) async throws {
        let item = try task(F.early, second: split ? F.late : nil, pinned: true)
        try await run([item], changed: [item.id]) { controller, plans, _ in
            let row = try #require(controller.rows.first)
            #expect(row.receiveReview?.reason == .pinned && !row.canUseCalendar)
            #expect(!row.reviewActions(in: [F.calendar: F.calendar]).contains(.useCalendar))
            #expect(plans.items.first?.plannedClock == F.early)
        }
    }

    @Test("首段被拖到后续段之后时，其镜像仍阻止同批另一项自动改到该时段")
    func rejectedMirror() async throws {
        let invalid = try task(F.early, second: F.between), other = try task(F.late)
        try await run([invalid, other], changed: [invalid.id, other.id]) { controller, plans, _ in
            let first = try #require(controller.rows.first { $0.id == invalid.id })
            let peer = try #require(controller.rows.first { $0.id == other.id })
            #expect(first.invalidFirstPart && !first.canUseCalendar)
            guard case let .overlap(nil, incoming, _) = peer.receiveReview?.reason else {
                Issue.record("越界镜像被漏掉"); return
            }
            #expect(incoming == peer.remote && controller.status == .review(2))
            #expect(plans.items.first { $0.id == other.id }?.plannedClock == F.late)
        }
    }

    @Test("已选日历不完整时暂停接收，不能用空结果替代未核实状态")
    func partial() async throws {
        let item = try task(F.early)
        try await run([item], changed: [item.id], query: { _ in .init(status: .partial) }) { controller, plans, _ in
            let row = try #require(controller.rows.first)
            #expect(row.receiveReview?.reason == .unknown && !row.canUseCalendar)
            #expect(plans.items.first?.plannedClock == F.early)
        }
    }

    @Test("仅日期截止可在当天调整，结束越过精确截止时预览和落库均拒绝", arguments: [false, true])
    func deadline(exact: Bool) async throws {
        var item = try task(F.early)
        let day = try #require(item.planned)
        item.due = exact ? F.target.exactDate(on: day) : day
        try await run([item], changed: [item.id]) { controller, plans, _ in
            let row = try #require(controller.rows.first)
            let saved = try #require(plans.items.first)
            if exact {
                #expect(row.receiveReview?.reason == .invalid && !row.canUseCalendar)
                #expect(saved.plannedClock == F.early)
                let target = try #require(row.remote)
                #expect(throws: (any Error).self) {
                    try plans.applyCalendarMove(saved, interval: target, version: plans.generation)
                }
            } else {
                #expect(controller.status == .current && saved.plannedClock == F.target)
            }
        }
    }

    @Test("重查期间新增忙碌时段阻止写入，重复会议只显示一次")
    func calendarChanged() async throws {
        let item = try task(F.early)
        let queried = OSAllocatedUnfairLock(initialState: false)
        try await run([item], changed: [item.id], query: { range in
            let alreadyRead = queried.withLock { prior in defer { prior = true }; return prior }
            guard alreadyRead else { return .init(status: .ready) }
            let event = CalendarBusySpan(start: range.start, end: range.end, isAllDay: false)
            return .init(status: .ready, spans: [event, event])
        }) { controller, plans, store in
            let row = try #require(controller.rows.first)
            guard case let .overlap(nil, nil, meetings) = row.receiveReview?.reason else {
                Issue.record("缺少日历时间冲突"); return
            }
            #expect(meetings.count == 1 && meetings.first == row.remote)
            #expect(plans.items.first?.plannedClock == F.early)
            #expect(try store.read().value.links[item.id]?.interval == row.local)
        }
    }

    @Test("接壤任务、全天日程和仅显示日历不阻止改期，原关联只保留一份")
    func adjacent() async throws {
        let item = try task(F.early), other = try task(F.end)
        try await run([item, other], changed: [item.id], query: { range in
            .init(status: .ready, spans: [.init(start: range.start, end: range.end, isAllDay: true),
                                         .init(start: range.start, end: range.end, isAllDay: false, displayOnly: true)])
        }) { controller, plans, store in
            #expect(controller.status == .current)
            let moved = try #require(plans.items.first { $0.id == item.id })
            #expect(moved.plannedClock == F.target && moved.actualMinutes == F.recorded)
            #expect(try store.read().value.links.count == 2)
        }
    }
}
