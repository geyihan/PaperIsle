import Foundation
import Testing
import os
@testable import PaperIsle

@MainActor
@Suite("Apple 日历同步事务")
struct CalendarSyncControllerTests {
    private enum Sample {
        static let calendar = "main", alternate = "alternate", account = "account", project = "样稿"
        static let title = "校对章节", otherTitle = "整理材料", sharedTitle = "保留的日程名称"
        static let remote = "action", projectID = "sample-project"
        static let history = "action.0"
        static let morning = PlanClock(hour: 9, minute: 15)
        static let noon = PlanClock(hour: 12, minute: 0)
        static let afternoon = PlanClock(hour: 14, minute: 30)
        static let minutes = 30, longer = 75, recorded = 12
        static var sources: [CalendarBusyFeed.Source] {
            [calendar, alternate].map {
                CalendarBusyFeed.Source(id: $0, label: $0, accountID: account, account: account,
                                        title: $0, writable: true)
            }
        }
    }
    private typealias S = Sample
    private typealias Feed = CalendarBusyFeed

    /// Assign a distinct ID to every create, even if the caller accidentally
    /// submits the same marker twice. A fake keyed by token would hide duplicates.
    private final class CalendarDouble: CalendarEventTransport {
        enum Failure { case beforeWrite, lostReceipt }
        struct State {
            var events = [String: CalendarEventRecord]()
            var writes = [CalendarEventDraft]()
            var fault: Failure?
            var republishOnFailure: CalendarSyncStore?
            var republished: CalendarSyncStore.Snapshot?
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        var snapshot: State { state.withLock { $0 } }

        func lookup(_ record: CalendarEventRecord) throws -> CalendarEventRecord? {
            snapshot.events[record.eventID]
        }

        func recover(token: UUID, calendarID: String, interval: DateInterval,
                     titleHash: String) throws -> CalendarEventRecord? {
            let matches = snapshot.events.values.filter {
                $0.token == token && $0.calendarID == calendarID && $0.interval == interval && $0.titleHash == titleHash
            }
            guard matches.count <= 1 else { throw CalendarSyncError.ambiguous }
            return matches.first
        }

        func save(_ draft: CalendarEventDraft, replacing expected: CalendarEventRecord?,
                  authorize: () throws -> Void) throws -> CalendarEventRecord {
            try draft.validate()
            try authorize()
            return try state.withLock { storage in
                let fault = storage.fault
                storage.fault = nil
                if fault != nil, let other = storage.republishOnFailure {
                    // Inject the bytes a second process can publish between a
                    // failed attempt and the controller's next read. A real
                    // pause and re-enable also leave the payload unchanged.
                    let original = try other.read()
                    storage.republished = try other.save(original.value, replacing: original)
                    storage.republishOnFailure = nil
                }
                if fault == .beforeWrite { throw CalendarSyncError.beforeWrite }
                if let expected, storage.events[expected.eventID] != expected { throw CalendarSyncError.stale }
                // A move to another calendar may receive a new EventKit identifier.
                var id = expected?.eventID ?? UUID().uuidString
                if let expected, expected.calendarID != draft.calendarID {
                    storage.events[expected.eventID] = nil
                    id = UUID().uuidString
                }
                let event = CalendarEventRecord(token: draft.token, eventID: id, calendarID: draft.calendarID,
                                                interval: draft.interval, titleHash: draft.titleHash)
                storage.events[id] = event
                storage.writes.append(draft)
                if fault == .lostReceipt { throw CalendarSyncError.ambiguous }
                return event
            }
        }

        func remove(_ expected: CalendarEventRecord, authorize: () throws -> Void) throws {
            try authorize()
            try state.withLock { storage in
                guard storage.events[expected.eventID] == expected else { throw CalendarSyncError.stale }
                storage.events[expected.eventID] = nil
            }
        }

        func createCalendar(name: String, accountID: String, authorize: () throws -> Void) throws -> String {
            throw CalendarSyncError.stale
        }

        func edit(_ event: CalendarEventRecord, interval: DateInterval, title: String? = nil) {
            let hash = title.map {
                CalendarEventDraft(token: event.token, calendarID: event.calendarID, interval: interval, title: $0).titleHash
            }
            let next = CalendarEventRecord(token: event.token, eventID: event.eventID, calendarID: event.calendarID,
                                           interval: interval, titleHash: hash ?? event.titleHash)
            state.withLock { $0.events[event.eventID] = next }
        }
    }

    @MainActor
    private final class Session {
        let workspace: Workspace
        let archive: CalendarSyncStore
        let events = CalendarDouble()
        let grant: OSAllocatedUnfairLock<Feed.Settings>
        var sources = S.sources
        let day = PlanPolicy.calendar.startOfDay(for: Date())

        init(workspace: Workspace, settings: Feed.Settings) {
            self.workspace = workspace
            archive = CalendarSyncStore(home: workspace.files.home)
            grant = OSAllocatedUnfairLock(initialState: settings)
        }

        func open() -> CalendarSyncController {
            let controller = CalendarSyncController(model: workspace, events: events,
                settings: { [grant] in grant.withLock { $0 } }, readable: { true },
                sources: { self.sources }, live: false)
            controller.start()
            return controller
        }

        func configured() throws -> CalendarSyncController {
            let controller = open()
            try controller.configure(CalendarSyncConfig(enabled: true, defaultCalendarID: S.calendar),
                                     replacing: controller.revision)
            return controller
        }

        func block(_ clock: PlanClock, minutes: Int = S.minutes) throws -> DateInterval {
            let start = try #require(clock.exactDate(on: day))
            return DateInterval(start: start, duration: TimeInterval(minutes) * GanttSlotPlan.secondsPerMinute)
        }

        func moveLocal(to clock: PlanClock?) throws {
            let original = try #require(workspace.plans.items.first)
            var task = original
            task.plannedClock = clock
            try workspace.plans.save(task, replacing: original)
        }

        func sync(_ controller: CalendarSyncController) async {
            controller.synchronize()
            await controller.waitForIdle()
        }

        func automatic(_ controller: CalendarSyncController) async {
            controller.runAutomatic()
            await controller.waitForIdle()
        }

        func row(_ controller: CalendarSyncController) async throws -> CalendarSyncRow {
            controller.preview()
            await controller.waitForIdle()
            return try #require(controller.rows.first)
        }
    }

    private func seed(_ model: Workspace) throws -> Session {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = try Feed.apply([S.calendar: CalendarIntegration.UI.defaultHex],
                                      replacing: Feed.settings(in: defaults), in: defaults)
        let session = Session(workspace: model, settings: settings)
        let item = PlanItem(title: S.title, planned: session.day, plannedClock: S.morning,
                            estimatedMinutes: S.minutes, actualMinutes: S.recorded)
        try session.workspace.plans.save(item, replacing: nil)
        return session
    }

    private func isolated(_ body: @MainActor (Session) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let session = try seed(Workspace(files: WorkspaceFiles(home: home)))
        try await body(session)
    }

    @Test("关闭日历时启动状态观察不会提前装载计划归档")
    func inactiveLaunch() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let disabled = Feed.settings(in: defaults)
        let controller = CalendarSyncController(model: model, events: CalendarDouble(),
            settings: { disabled }, readable: { false }, sources: { [] })
        controller.start()
        #expect(controller.status == .unknown)
        let item = PlanItem(title: S.title)
        try PlanStore(home: home).save(item, replacing: nil)
        #expect(model.plans.items.map(\.id) == [item.id])
    }

    @Test("状态读取不触发写入，重启、规则和任务变更后重新核对")
    func passiveStatus() async throws {
        try await isolated { session in
            let controller = try session.configured()
            #expect(controller.status == .unknown)
            #expect(!controller.busy)
            controller.preview()
            #expect(controller.status == .working)
            await controller.waitForIdle()
            #expect(controller.status == .changes(1))
            #expect(controller.status.filter == .changes)
            #expect(session.events.snapshot.writes.isEmpty)
            try session.moveLocal(to: S.noon)
            #expect(controller.status == .unknown)
            #expect(controller.report == nil)
            await session.sync(controller)
            #expect(controller.status == .current)
            #expect(session.events.snapshot.writes.count == 1)
            let reopened = session.open()
            #expect(reopened.status == .unknown)
            #expect(!reopened.busy)
            var rules = controller.config
            rules.defaultCalendarID = S.alternate
            try controller.configure(rules, replacing: controller.revision)
            #expect(controller.status == .unknown)
            #expect(session.events.snapshot.writes.count == 1)
        }
    }

    @Test("确认前改名或失去写权限时整批停止，不沿用同一个日历标识的旧预览", arguments: [false, true])
    func staleDestination(readOnly: Bool) async throws {
        try await isolated { session in
            let other = PlanItem(title: S.otherTitle, planned: session.day, project: try PlanFacet.local(S.project),
                                 plannedClock: S.noon, estimatedMinutes: S.minutes)
            try session.workspace.plans.save(other, replacing: nil)
            let controller = session.open()
            var config = CalendarSyncConfig(enabled: true, automatic: true, defaultCalendarID: S.calendar)
            let project = try #require(try controller.projection(for: config).projects.first)
            config.mappings[project.id] = S.alternate
            try controller.configure(config, replacing: controller.revision)
            _ = try await session.row(controller)
            let selected = Set(controller.rows.map(\.id))
            #expect(selected.count == 2)
            let target = try #require(session.sources.firstIndex { $0.id == S.alternate })
            if readOnly { session.sources[target].writable = false }
            else { session.sources[target].title = S.otherTitle }
            controller.synchronize(ids: selected)
            await controller.waitForIdle()
            #expect(controller.status == .failed)
            #expect(session.events.snapshot.writes.isEmpty)
            #expect(try session.archive.read().value.links.isEmpty)

            // A changed label can be confirmed on a fresh preview. A read-only
            // destination stays out of automatic writes without starving others.
            if readOnly {
                await session.automatic(controller)
                #expect(session.events.snapshot.writes.map(\.calendarID) == [S.calendar])
                #expect(controller.status == .review(1))
                #expect(try session.archive.read().value.links[other.reviewIdentity] == nil)
            } else {
                _ = try await session.row(controller)
                controller.synchronize(ids: selected)
                await controller.waitForIdle()
                #expect(controller.status == .current)
                #expect(session.events.snapshot.writes.count == selected.count)
            }
        }
    }

    @Test("自动创建仅限今天和未来，手动模式与暂停期间不会新增")
    func automaticHorizon() async throws {
        try await isolated { session in
            let plans = session.workspace.plans
            let today = try #require(plans.items.first)
            let calendar = PlanPolicy.calendar
            let past = try #require(calendar.date(byAdding: .day, value: -1, to: session.day))
            let future = try #require(calendar.date(byAdding: .day, value: 1, to: session.day))
            let later = PlanItem(title: S.otherTitle, planned: future, plannedClock: S.morning)
            try plans.save(PlanItem(title: S.title, planned: past, plannedClock: S.noon), replacing: nil)
            try plans.save(later, replacing: nil)
            let controller = try session.configured()
            await session.automatic(controller)
            #expect(session.events.snapshot.writes.isEmpty)
            var rules = controller.config
            rules.automatic = true
            try controller.configure(rules, replacing: controller.revision)
            await session.automatic(controller)
            #expect(controller.linkedOccurrences == [today.reviewIdentity, later.reviewIdentity])
            controller.pause()
            try plans.save(PlanItem(title: S.otherTitle, planned: future, plannedClock: S.noon), replacing: nil)
            await session.automatic(controller)
            await session.automatic(session.open())
            #expect(session.events.snapshot.writes.count == 2)
        }
    }

    @Test("自动接收日历改期，任务完成后原日程只标记一次")
    func automaticCompletion() async throws {
        try await isolated { session in
            let controller = session.open()
            let rules = CalendarSyncConfig(enabled: true, automatic: true, includeTitles: true,
                                           defaultCalendarID: S.calendar)
            try controller.configure(rules, replacing: controller.revision)
            await session.automatic(controller)
            let event = try #require(session.events.snapshot.events.values.first)
            let target = try session.block(S.afternoon)
            session.events.edit(event, interval: target)
            await session.automatic(controller)
            let moved = try #require(session.workspace.plans.items.first)
            #expect(moved.plannedClock == S.afternoon)
            var done = moved
            done.status = .done
            done.completed = target.end
            try session.workspace.plans.save(done, replacing: moved)
            await session.automatic(controller)
            await session.automatic(controller)
            let result = session.events.snapshot
            #expect(result.events.count == 1 && result.events[event.eventID]?.interval == target)
            #expect(result.writes.count == 2 && result.writes.last?.title == CalendarSyncPolicy.completionPrefix + S.title)
        }
    }

    @Test("隔离的 OmniFocus 快照按项目单独写入，日历改期只改纸屿排期")
    func mixedOrigins() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let session = try seed(model)
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            try #require(model.extensions.refresh == .manual && !model.extensions.background)
            let start = try session.block(S.morning).start
            let project = PlanFacet(id: S.projectID, path: [S.project])
            let action = OmniPlanRecord(id: S.remote, title: S.title, project: project, tags: [],
                                        planned: start, due: nil, completed: nil, status: .open)
            let source = OmniCatalog(folders: [], projects: [.init(id: project.id, name: project.name, folderID: nil)],
                taskIDs: [S.remote], parents: [:], tags: [], plannedDates: [S.remote: start], displayOnly: [],
                completionStates: [S.remote: .init(repeating: false, past: false, modified: nil)],
                taskMeta: [S.remote: .init(estimatedMinutes: S.minutes)])
            try model.plans.mergeSnapshot(OmniSnapshot(items: [action], catalog: source), links: [])
            let controller = session.open()
            var config = CalendarSyncConfig(enabled: true, automatic: true, origins: [.local, .omniFocus],
                                            defaultCalendarID: S.calendar)
            let directory = try controller.projection(for: config)
            let target = try #require(directory.projects.first { $0.origin == .omniFocus && !$0.isFolder })
            config.mappings[target.id] = S.alternate
            try controller.configure(config, replacing: controller.revision)
            await session.automatic(controller)
            let links = try session.archive.read().value.links.values
            let event = try #require(links.first { $0.origin == .omniFocus }?.record)
            #expect(event.calendarID == S.alternate && links.first { $0.origin == .local }?.calendarID == S.calendar)
            session.events.edit(event, interval: try session.block(S.noon, minutes: S.longer))
            await session.automatic(controller)
            await session.automatic(controller)
            let moved = try #require(model.plans.items.first { $0.remoteID == S.remote })
            #expect(moved.plannedClock == S.noon && moved.estimatedMinutes == S.longer)
            #expect(model.plans.catalog == source && session.events.snapshot.writes.count == 2)
            #expect(model.plans.items.first { $0.origin == .local }?.plannedClock == S.morning)

            // A pending OmniFocus operation must not move this occurrence.
            let checkpoint = OmniWriteCheckpoint(home: model.files.home)
            let reservation = try checkpoint.acquire().reserve()
            #expect(throws: (any Error).self) { try controller.projection(for: controller.config) }
            let held = try #require(session.events.snapshot.events[event.eventID])
            session.events.edit(held, interval: try session.block(S.afternoon))
            await session.automatic(controller)
            #expect(model.plans.items.first { $0.remoteID == S.remote }?.plannedClock == S.noon)
            try checkpoint.acquire().clear(reservation)

            // Clearing local copies changes UUIDs. Restore a verified association
            // explicitly without creating a second event in either calendar.
            try model.plans.clearRemote()
            try model.plans.mergeSnapshot(OmniSnapshot(items: [action], catalog: source), links: [])
            await session.automatic(controller)
            let restored = try #require(controller.rows.first { $0.origin == .omniFocus })
            #expect(restored.state == .restored && restored.id != moved.reviewIdentity)
            #expect(session.events.snapshot.writes.count == 2)
            controller.resolve(restored, action: .relink)
            await controller.waitForIdle()
            let repaired = try session.archive.read().value
            #expect(repaired.links[restored.id]?.record?.eventID == event.eventID)
            #expect(repaired.links[moved.reviewIdentity] == nil)
            #expect(session.events.snapshot.events.count == 2 && session.events.snapshot.writes.count == 2)
            let version = model.plans.generation
            #expect(controller.report != nil)
            model.omniRefresh.wroteTask(.needsRefresh(OmniWritePolicy.pending.message))
            #expect(model.plans.generation == version && controller.report == nil)
        }
    }

    private func recurringSnapshot(start: Date, history: Date? = nil, minutes: Int = S.minutes) -> OmniSnapshot {
        let ids = history == nil ? [S.remote] : [S.remote, S.history]
        var dates = [S.remote: start]
        dates[S.history] = history
        var states = [String: OmniCatalog.CompletionState]()
        var metadata = [String: OmniCatalog.TaskMeta]()
        let records = ids.map { key -> OmniPlanRecord in
            let past = key == S.history
            states[key] = .init(repeating: true, past: past, modified: nil)
            metadata[key] = .init(estimatedMinutes: minutes)
            return OmniPlanRecord(id: key, title: S.title, project: nil, tags: [], planned: dates[key], due: nil,
                                  completed: past ? history : nil, status: past ? .completed : .open)
        }
        return OmniSnapshot(items: records, catalog: OmniCatalog(
            folders: [], projects: [], taskIDs: ids, parents: [:], tags: [], plannedDates: dates,
            displayOnly: [], completionStates: states, taskMeta: metadata))
    }

    @Test("重复任务换实例时，原时刻只有已确认历史归属才可新建，另一次排期照常同步",
          arguments: [true, false])
    func recurringIdentity(verified: Bool) async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let session = try seed(model)
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            let original = try session.block(S.morning)
            try model.plans.mergeSnapshot(recurringSnapshot(start: original.start), links: [])
            let controller = session.open()
            let rules = CalendarSyncConfig(enabled: true, automatic: true, origins: [.omniFocus],
                                           defaultCalendarID: S.calendar)
            try controller.configure(rules, replacing: controller.revision)
            await session.automatic(controller)
            let old = try #require(session.archive.read().value.links.values.first)
            let event = try #require(old.record)
            try #require(event.interval == original)

            // Same source ID and start. A new estimate alone cannot prove a new occurrence.
            let history = verified ? original.start : original.end
            try model.plans.mergeSnapshot(recurringSnapshot(start: original.start, history: history, minutes: S.longer),
                                          links: [])
            let active = try #require(model.plans.items.first { $0.remoteID == S.remote })
            try #require(active.id == old.taskID && active.reviewIdentity != old.occurrence)
            let inherited = model.plans.items.contains { $0.reviewIdentity == old.occurrence }
            try #require(inherited == verified)
            let scope = try CalendarWriteScope(projection: controller.projection(for: rules), items: model.plans.items,
                config: rules, directory: CalendarWriteDirectory(S.sources),
                snapshot: controller.writeReviewSnapshot(), day: session.day)
            #expect((scope.targets[S.calendar]?.new ?? .zero) == (verified ? 1 : .zero))
            await session.automatic(controller)
            let resumed = session.open()
            await session.automatic(resumed)
            let row = try await session.row(resumed)
            #expect(row.id == active.reviewIdentity)
            if verified {
                #expect(row.state == .current && session.events.snapshot.writes.count == 2)
            } else {
                #expect(row.state == .restored && row.remote == nil)
                #expect(session.events.snapshot.writes.count == 1)
                #expect(try session.archive.read().value.links[active.reviewIdentity] == nil)
                let next = try session.block(S.noon)
                try model.plans.mergeSnapshot(recurringSnapshot(start: next.start, history: history), links: [])
                await session.automatic(resumed)
                #expect(session.events.snapshot.writes.last?.interval == next)
            }
            #expect(session.events.snapshot.events[event.eventID] == event)
            #expect(session.events.snapshot.events.count == 2 && session.events.snapshot.writes.count == 2)
        }
    }

    @Test("按项目覆盖默认目标，手动仅同步勾选项，重复同步与重启不增加副本")
    func selectedProjects() async throws {
        try await isolated { session in
            let other = PlanItem(title: S.otherTitle, planned: session.day, project: try PlanFacet.local(S.project),
                                 plannedClock: S.noon, estimatedMinutes: S.minutes)
            try session.workspace.plans.save(other, replacing: nil)
            let controller = session.open()
            var config = CalendarSyncConfig(enabled: true, defaultCalendarID: S.calendar)
            let projection = try controller.projection(for: config)
            let project = try #require(projection.projects.first)
            config.mappings[project.id] = S.alternate
            try controller.configure(config, replacing: controller.revision)
            _ = try await session.row(controller)
            #expect(controller.rows.count == 2 && session.events.snapshot.writes.isEmpty)
            controller.synchronize(ids: [other.reviewIdentity])
            await controller.waitForIdle()
            let writes = session.events.snapshot.writes
            #expect(writes.count == 1 && writes.first?.calendarID == S.alternate)
            #expect(writes.first?.title == CalendarSyncPolicy.busyTitle)
            let resumed = session.open()
            #expect(resumed.config == config)
            await session.sync(resumed)
            await session.sync(resumed)
            let result = session.events.snapshot
            #expect(result.events.count == 2 && result.writes.count == 2)
            #expect(Set(result.events.values.map(\.calendarID)) == [S.calendar, S.alternate])
        }
    }

    @Test("本地改期更新原日程，日历改期和时长回到纸屿，不回声写入或增加实耗")
    func roundTrip() async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let original = try #require(session.events.snapshot.events.values.first)
            try session.moveLocal(to: S.noon)
            await session.sync(controller)
            let updated = try #require(session.events.snapshot.events[original.eventID])
            let noon = try session.block(S.noon)
            #expect(updated.token == original.token && updated.interval == noon)
            let changed = try session.block(S.afternoon, minutes: S.longer)
            session.events.edit(updated, interval: changed)
            let preview = try await session.row(controller)
            #expect(preview.state == .receive && preview.remote == changed)
            #expect(session.workspace.plans.items.first?.plannedClock == S.noon)
            controller.synchronize(ids: [preview.id])
            await controller.waitForIdle()
            let receipt = try #require(session.archive.read().value.links[preview.id]?.record)
            #expect(receipt.interval == changed)
            let task = try #require(session.workspace.plans.items.first)
            #expect(task.plannedClock == S.afternoon && task.estimatedMinutes == S.longer)
            #expect(task.actualMinutes == S.recorded)
            await session.sync(controller)
            #expect(session.events.snapshot.writes.count == 2 && session.events.snapshot.events.count == 1)
        }
    }

    @Test("双方改期停在冲突，采用日历时间后继续尊重日历的自定义标题")
    func conflict() async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let event = try #require(session.events.snapshot.events.values.first)
            try session.moveLocal(to: S.noon)
            session.events.edit(event, interval: try session.block(S.afternoon), title: S.sharedTitle)
            await session.sync(controller)
            let row = try await session.row(controller)
            #expect(row.state == .conflict && session.workspace.plans.items.first?.plannedClock == S.noon)
            #expect(controller.status == .review(1))
            #expect(controller.status.filter == .review)
            controller.resolve(row, action: .useCalendar)
            await controller.waitForIdle()
            #expect(session.workspace.plans.items.first?.plannedClock == S.afternoon)
            let live = try #require(session.events.snapshot.events[event.eventID])
            session.events.edit(live, interval: try session.block(S.morning))
            await session.sync(controller)
            await session.sync(controller)
            let original = try #require(session.workspace.plans.items.first)
            #expect(original.title == S.title && original.plannedClock == S.morning)
            #expect(session.events.snapshot.writes.count == 1)
            try session.moveLocal(to: S.noon)
            await session.sync(controller)
            await session.sync(controller)
            let updated = try #require(session.events.snapshot.events[event.eventID])
            let noon = try session.block(S.noon)
            #expect(updated.titleHash == live.titleHash && updated.interval == noon)
            #expect(session.events.snapshot.writes.count == 2)
        }
    }

    @Test("两边改到同一时刻或日历更新丢失回执后，重启补回执仍保留已确认的自定义标题",
          arguments: [false, true])
    func retainedTitleAfterReconciliation(lostReceipt: Bool) async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let original = try #require(session.events.snapshot.events.values.first)
            session.events.edit(original, interval: original.interval, title: S.sharedTitle)
            let conflict = try await session.row(controller)
            try #require(conflict.state == .conflict)
            controller.resolve(conflict, action: .useCalendar)
            await controller.waitForIdle()
            let accepted = try #require(session.archive.read().value.links[conflict.id])
            try #require(accepted.acceptedLocalTitle == original.titleHash && accepted.titleHash != original.titleHash)

            let target = try session.block(S.noon)
            try session.moveLocal(to: S.noon)
            if lostReceipt {
                session.events.state.withLock { $0.fault = .lostReceipt }
                await session.sync(controller)
                #expect(controller.problem != nil)
            } else {
                session.events.edit(try #require(accepted.record), interval: target)
            }
            let before = session.events.snapshot
            let event = try #require(before.events[original.eventID])
            try #require(event.interval == target && event.titleHash == accepted.titleHash)
            let resumed = session.open()
            let row = try await session.row(resumed)
            #expect(row.state == .current)
            let confirmed = try #require(session.archive.read().value.links[conflict.id])
            #expect(confirmed.record == event && confirmed.acceptedLocalTitle == accepted.acceptedLocalTitle)
            await session.sync(resumed)
            await session.sync(session.open())
            #expect(session.events.snapshot.events == before.events)
            #expect(session.events.snapshot.writes == before.writes)

            // When Calendar itself returns to the local title, clear the exception.
            session.events.edit(event, interval: target, title: CalendarSyncPolicy.busyTitle)
            await session.sync(resumed)
            let reset = try #require(session.archive.read().value.links[conflict.id])
            #expect(reset.acceptedLocalTitle == nil && reset.titleHash == original.titleHash)
            #expect(session.events.snapshot.writes == before.writes)
        }
    }

    @Test("同名同时间的两项任务各自保留独立关联，一批改期连续更新两条计划")
    func multipleReceipts() async throws {
        try await isolated { session in
            let copy = PlanItem(title: S.title, planned: session.day, plannedClock: S.morning,
                                estimatedMinutes: S.minutes)
            try session.workspace.plans.save(copy, replacing: nil)
            let controller = try session.configured()
            await session.sync(controller)
            let receipts = try session.archive.read().value.links
            try #require(receipts.count == 2)
            for (id, link) in receipts {
                let event = try #require(link.record)
                let clock = id == copy.reviewIdentity ? S.noon : S.afternoon
                session.events.edit(event, interval: try session.block(clock))
            }
            _ = try await session.row(controller)
            #expect(controller.rows.allSatisfy { $0.state == .receive })
            controller.synchronize(ids: Set(receipts.keys))
            await controller.waitForIdle()
            for item in session.workspace.plans.items {
                let expected = item.id == copy.id ? S.noon : S.afternoon
                #expect(item.plannedClock == expected)
            }
            await session.sync(controller)
            #expect(session.events.snapshot.writes.count == 2)
        }
    }

    @Test("主动解除关联后原日程仍在，明确重建也不能制造第二份")
    func detachedCopy() async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let event = try #require(session.events.snapshot.events.values.first)
            let current = try await session.row(controller)
            controller.resolve(current, action: .detach)
            await controller.waitForIdle()
            let detached = try await session.row(controller)
            #expect(detached.state == .detached)
            controller.resolve(detached, action: .recreate)
            await controller.waitForIdle()
            let result = session.events.snapshot
            #expect(result.writes.count == 1 && result.events[event.eventID] == event)
        }
    }

    @Test("同值重存换代后，旧批次不能沿用新授权或其他进程的待核对占位", arguments: [false, true])
    func staleBatchAfterFailure(pending: Bool) async throws {
        try await isolated { session in
            let controller = try session.configured()
            if !pending {
                // An update in the original calendar does not stage a new link.
                await session.sync(controller)
                try session.moveLocal(to: S.noon)
            }
            let other = PlanItem(title: S.otherTitle, planned: session.day, plannedClock: S.afternoon)
            try session.workspace.plans.save(other, replacing: nil)
            _ = try await session.row(controller)
            let ids = Set(controller.rows.map(\.id))
            try #require(ids.count == 2 && ids.contains(other.reviewIdentity))
            let archive = CalendarSyncStore(home: session.archive.home)
            session.events.state.withLock {
                $0.republishOnFailure = archive
                $0.fault = pending ? .lostReceipt : .beforeWrite
            }
            controller.synchronize(ids: ids)
            await controller.waitForIdle()
            let republished = try #require(session.events.snapshot.republished)
            #expect(try archive.read() == republished)
            #expect(controller.problem != nil)
            #expect(session.events.snapshot.writes.count == 1)
            #expect(republished.value.links[other.reviewIdentity] == nil)
        }
    }

    @Test("本批次自己回滚或遗失回执时仍可同步下一项，重新核对不重复创建", arguments: [false, true])
    func continuedBatchAfterOwnFailure(lostReceipt: Bool) async throws {
        try await isolated { session in
            let controller = try session.configured()
            let first = try #require(session.workspace.plans.items.first)
            let other = PlanItem(title: S.otherTitle, planned: session.day, plannedClock: S.afternoon)
            try session.workspace.plans.save(other, replacing: nil)
            session.events.state.withLock { $0.fault = lostReceipt ? .lostReceipt : .beforeWrite }
            await session.sync(controller)
            let links = try session.archive.read().value.links
            #expect(controller.problem != nil)
            #expect(links[other.reviewIdentity]?.status == .linked)
            if lostReceipt {
                let held = try #require(links[first.reviewIdentity])
                #expect(held.status == .pending && held.token == session.events.snapshot.writes.first?.token)
            } else {
                #expect(links[first.reviewIdentity] == nil)
            }
            let reopened = session.open()
            await session.sync(reopened)
            await session.sync(reopened)
            let resolved = try session.archive.read().value.links
            #expect(resolved[first.reviewIdentity]?.status == .linked)
            #expect(resolved[other.reviewIdentity] == links[other.reviewIdentity])
            #expect(session.events.snapshot.events.count == 2 && session.events.snapshot.writes.count == 2)
        }
    }

    @Test("过期任务及日历预览均不能授权后续变更")
    func stalePreview() async throws {
        try await isolated { session in
            let controller = try session.configured()
            let create = try await session.row(controller)
            try session.moveLocal(to: S.noon)
            controller.synchronize(ids: [create.id])
            await controller.waitForIdle()
            #expect(session.events.snapshot.writes.isEmpty)
            await session.sync(controller)
            let event = try #require(session.events.snapshot.events.values.first)
            session.events.edit(event, interval: try session.block(S.afternoon))
            let before = try await session.row(controller)
            #expect(before.state == .receive)
            session.events.edit(event, interval: try session.block(S.morning))
            controller.synchronize(ids: [before.id])
            await controller.waitForIdle()
            #expect(session.workspace.plans.items.first?.plannedClock == S.noon)
            #expect(session.events.snapshot.writes.count == 1)
        }
    }

    @Test("日历删除只解除关联，重启后仍需明确重建，取消排期需单独移除日程")
    func deletion() async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let original = try #require(session.events.snapshot.events.values.first)
            session.events.state.withLock { $0.events[original.eventID] = nil }
            await session.sync(controller)
            let resumed = session.open()
            await session.sync(resumed)
            let row = try await session.row(resumed)
            #expect(row.state == .detached && session.events.snapshot.events.isEmpty)
            #expect(session.workspace.plans.items.first?.plannedClock == S.morning)
            resumed.resolve(row, action: .recreate)
            await resumed.waitForIdle()
            let recreated = try #require(session.events.snapshot.events.values.first)
            #expect(recreated.eventID != original.eventID && session.events.snapshot.writes.count == 2)
            try session.moveLocal(to: nil)
            await session.sync(resumed)
            let clear = try await session.row(resumed)
            #expect(clear.state == .unscheduled && session.events.snapshot.events.count == 1)
            resumed.resolve(clear, action: .remove)
            await resumed.waitForIdle()
            #expect(session.events.snapshot.events.isEmpty && session.workspace.plans.items.count == 1)
        }
    }

    @Test("确定写入前失败可重试，写入后遗失回执则只认领原事件")
    func recovery() async throws {
        try await isolated { session in
            let controller = try session.configured()
            session.events.state.withLock { $0.fault = .beforeWrite }
            await session.sync(controller)
            #expect(try session.archive.read().value.links.isEmpty)
            session.events.state.withLock { $0.fault = .lostReceipt }
            await session.sync(controller)
            let event = try #require(session.events.snapshot.events.values.first)
            let pending = try #require(session.archive.read().value.links.values.first)
            #expect(pending.status == .pending && pending.token == event.token)
            let resumed = session.open()
            await session.sync(resumed)
            await session.sync(resumed)
            let confirmed = try #require(session.archive.read().value.links[pending.occurrence])
            #expect(confirmed.status == .linked && confirmed.record == event)
            #expect(session.events.snapshot.events.count == 1 && session.events.snapshot.writes.count == 1)
        }
    }

    @Test("换目标日历后回执遗失，重启只认领新日历中的唯一原标记")
    func interruptedTransfer() async throws {
        try await isolated { session in
            let controller = try session.configured()
            await session.sync(controller)
            let first = try #require(session.events.snapshot.events.values.first)
            var config = controller.config
            config.defaultCalendarID = S.alternate
            try controller.configure(config, replacing: controller.revision)
            session.events.state.withLock { $0.fault = .lostReceipt }
            await session.sync(controller)
            let moved = try #require(session.events.snapshot.events.values.first)
            #expect(moved.calendarID == S.alternate && moved.eventID != first.eventID && moved.token == first.token)
            let resumed = session.open()
            await session.sync(resumed)
            await session.sync(resumed)
            let receipt = try #require(session.archive.read().value.links.values.first)
            #expect(receipt.status == .linked && receipt.record == moved)
            #expect(session.events.snapshot.writes.count == 2 && session.events.snapshot.events.count == 1)
        }
    }

    @Test("同一轮发起同步后立即暂停，排队中的工作不能继续写入")
    func immediatePause() async throws {
        try await isolated { session in
            let controller = try session.configured()
            controller.synchronize()
            controller.pause()
            await controller.waitForIdle()
            #expect(session.events.snapshot.writes.isEmpty && !controller.config.enabled)
            let archive = try session.archive.read().value
            #expect(archive.links.isEmpty && !archive.config.enabled)
        }
    }

    @Test("暂停写入后旧窗口不能继续同步，重新开启读取不能继承旧授权")
    func revoke() async throws {
        try await isolated { session in
            let controller = try session.configured()
            let second = session.open()
            let create = try await session.row(controller)
            _ = try controller.writeReviewSnapshot()
            second.pause()
            #expect(throws: (any Error).self) { try controller.writeReviewSnapshot() }
            controller.synchronize(ids: [create.id])
            await controller.waitForIdle()
            #expect(session.events.snapshot.writes.isEmpty)
            let enabled = try session.configured()
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let replacement = try Feed.apply([S.calendar: CalendarIntegration.UI.defaultHex],
                                             replacing: Feed.settings(in: defaults), in: defaults)
            session.grant.withLock { $0 = replacement }
            await session.sync(enabled)
            #expect(session.events.snapshot.writes.isEmpty && !session.open().config.enabled)
        }
    }
}
