import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("Apple 日历回链只定位已授权的当前任务")
struct CalendarTaskBacklinkTests {
    private typealias Link = CalendarTaskBacklink
    private typealias Feed = CalendarBusyFeed
    private typealias Store = CalendarSyncStore
    private enum Sample {
        static let title = "准备材料", calendar = "calendar", event = "event", other = "other"
        static let remote = "remote-action", prior = remote + ".0"
        static let clock = PlanClock(hour: 9, minute: 0)
        static let instant = Date(timeIntervalSince1970: 1_800_000_000)
        static let interval = DateInterval(start: instant, duration: 1_800)
        static let day = PlanPolicy.calendar.startOfDay(for: instant)
        static let token = "12345678-9ABC-4DEF-ABCD-1234567890AB"
    }

    private func archive(for item: PlanItem, token: UUID, grant: UUID? = nil) throws -> CalendarSyncArchive {
        let draft = CalendarEventDraft(token: token, calendarID: Sample.calendar, interval: Sample.interval,
                                       title: CalendarSyncPolicy.busyTitle)
        var link = CalendarSyncLink(item: item, draft: draft)
        try link.adopt(.init(token: token, eventID: Sample.event, calendarID: draft.calendarID,
                             interval: draft.interval, titleHash: draft.titleHash))
        var archive = CalendarSyncArchive()
        archive.config = .init(enabled: true, origins: [item.origin], defaultCalendarID: Sample.calendar)
        archive.grant = grant
        archive.links[link.occurrence] = link
        return archive
    }

    @Test("只接受无额外字段的规范随机令牌，不接受命令、转义、相对路径或小写替身")
    func exactURL() throws {
        let token = try #require(UUID(uuidString: Sample.token))
        let url = CalendarEventMarker.url(token)
        let prefix = "paperisle://calendar-task/"
        let raw = prefix + Sample.token
        #expect(url.absoluteString == raw)
        #expect(ReadingDestination(url) == .calendarTask(token))
        #expect(Desktop.destination(url) == nil && TaskBacklink.parse(url) == nil)
        let invalid = [prefix, prefix + Sample.other, prefix + Sample.token.lowercased(),
                       raw + "/", raw + "?complete=1", raw + "#", raw + "/remove",
                       prefix + "/" + Sample.token, prefix + "%31" + String(Sample.token.dropFirst()),
                       raw.replacingOccurrences(of: "://", with: "://user@"),
                       raw.replacingOccurrences(of: "task/", with: "task:80/"),
                       prefix + String(repeating: "a", count: MeetingPolicy.identifierLimit)]
        for value in invalid {
            let bad = try #require(URL(string: value))
            #expect(CalendarEventMarker.token(bad) == nil && ReadingDestination(bad) == nil)
        }
        let relative = try #require(URL(string: Sample.token, relativeTo: URL(string: prefix)))
        #expect(ReadingDestination(relative) == nil)
    }

    @Test("旧授权、已解除、待核对、来源关闭、目标变化或超出工作范围均拒绝")
    func scopeAndReceipt() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = Store(home: home)
        let token = UUID()
        let item = PlanItem(title: Sample.title, planned: Sample.day, project: ActionFixture.facet,
                            plannedClock: Sample.clock)
        let original = try archive(for: item, token: token)
        func resolve(_ value: CalendarSyncArchive, _ key: UUID, grant: UUID? = nil,
                     preferences: PlanPreferences = .init()) throws -> PlanItem {
            let snapshot = try store.save(value, replacing: store.read())
            return try Link.resolve(key, in: snapshot, grant: grant, items: [item],
                                    preferences: preferences, catalog: nil, omniEnabled: false)
        }
        #expect(try resolve(original, token) == item)
        #expect(throws: Problem.self) { try resolve(original, UUID()) }
        #expect(throws: Problem.self) { try resolve(original, token, grant: UUID()) }
        var preferences = PlanPreferences()
        preferences.workScope.excludedProjects = [ActionFixture.facet.id]
        #expect(throws: Problem.self) { try resolve(original, token, preferences: preferences) }
        var changed = original
        changed.config.enabled = false
        #expect(throws: Problem.self) { try resolve(changed, token) }
        changed = original
        changed.config.origins = [.omniFocus]
        #expect(throws: Problem.self) { try resolve(changed, token) }
        changed = original
        changed.config.defaultCalendarID = Sample.other
        #expect(throws: Problem.self) { try resolve(changed, token) }
        changed = original
        changed.links[item.id]?.status = .detached
        #expect(throws: Problem.self) { try resolve(changed, token) }
        changed.links[item.id]?.status = .pending
        changed.links[item.id]?.eventID = nil
        #expect(throws: Problem.self) { try resolve(changed, token) }
    }

    @Test("OmniFocus 只定位当前执行实例，同任务换期、历史或停用后拒绝")
    func occurrence() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = Store(home: home)
        let token = UUID(), grant = UUID()
        var item = ActionFixture.item(Sample.remote)
        item.reviewID = UUID()
        let prior = PlanItem(reviewID: item.id, title: Sample.title, origin: .omniFocus,
                             status: .done, completed: Sample.day, project: ActionFixture.facet, remoteID: Sample.prior)
        let archive = try archive(for: item, token: token, grant: grant)
        let snapshot = try store.save(archive, replacing: store.read())
        var catalog = ActionFixture.catalog([item, prior])
        catalog.completionStates?[Sample.remote] = .init(repeating: true, past: false, modified: nil)
        catalog.completionStates?[Sample.prior] = .init(repeating: true, past: true, modified: nil)
        func resolve(_ row: PlanItem, enabled: Bool = true) throws -> PlanItem {
            try Link.resolve(token, in: snapshot, grant: grant, items: [row, prior], preferences: .init(),
                             catalog: catalog, omniEnabled: enabled)
        }
        #expect(try resolve(item) == item)
        #expect(throws: Problem.self) { try resolve(item, enabled: false) }
        var next = item
        next.reviewID = UUID()
        #expect(throws: Problem.self) { try resolve(next) }
        next = item
        next.id = UUID()
        #expect(throws: Problem.self) { try resolve(next) }
        catalog.completionStates?[Sample.remote] = .init(repeating: true, past: true, modified: nil)
        #expect(throws: Problem.self) { try resolve(item) }
    }

    @Test("回链只打开纸屿详情，不抢占其他弹窗，权限撤销后不展示任务")
    func inspect() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let access = try Feed.apply([Sample.calendar: CalendarIntegration.UI.defaultHex],
                                    replacing: Feed.settings(in: defaults), in: defaults)
        let token = UUID()
        try await WorkspaceTestStartup.run { files in
            try LocalState(examples: false).save(to: files.settings)
            let plans = PlanStore(home: files.home)
            try plans.save(PlanItem(title: Sample.title, planned: Sample.day, plannedClock: Sample.clock), replacing: nil)
            let item = try #require(plans.items.first)
            let store = Store(home: files.home)
            let value = try archive(for: item, token: token, grant: access.grant)
            try store.save(value, replacing: store.read())
            return item
        } operation: { model, item in
            let store = Store(home: model.files.home)
            let before = try store.read()
            model.panel = .quickOpen
            await model.inspectCalendarTask(token, settings: { access }, readable: { true })
            guard case .quickOpen = model.panel else { Issue.record("回链覆盖了原弹窗"); return }
            model.panel = nil
            var allowed = true
            await model.inspectCalendarTask(token, settings: { access }, readable: {
                defer { allowed = false }
                return allowed
            })
            #expect(model.panel == nil && model.planner.inspectionID == nil)
            await model.inspectCalendarTask(token, settings: { access }, readable: { true })
            guard case .planner(let seed, let today) = model.panel else { Issue.record("未打开计划中心"); return }
            #expect(!today && seed == item && model.planner.inspectionID == item.id)
            #expect(model.plans.items == [item] && !model.omniWrites.busy && model.omniRefresh.reading == nil)
            #expect(try store.read() == before)
        }
    }
}
