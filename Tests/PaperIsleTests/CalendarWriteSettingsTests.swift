import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("日历写入目标与项目匹配")
struct CalendarWriteSettingsTests {
    private typealias Source = CalendarBusyFeed.Source
    private typealias Project = CalendarTaskProjection.Project
    private typealias Directory = CalendarWriteDirectory

    private enum Sample {
        static let main = "account-main", other = "account-other", subscriptions = "subscriptions"
        static let work = "calendar-work", study = "calendar-study", holiday = "calendar-holiday"
        static let workTitle = "发布计划", studyTitle = "Design", holidayTitle = "假日"
        static let accountLabel = "示例账户"
        static let project = LibraryFormat.sha(Data(workTitle.utf8))
        static let day = "2026-12-28", previousDay = -1
        static let start = PlanClock(hour: 10, minute: 0)
        static let duration: TimeInterval = 1_800
    }

    private func source(_ id: String, _ name: String, account: String = Sample.main, writable: Bool = true) -> Source {
        var result = Source(id: id, label: Sample.accountLabel + PlanCalendarLayout.separator + name)
        result.accountID = account
        result.account = Sample.accountLabel
        result.title = name
        result.writable = writable
        return result
    }

    private var work: Source { source(Sample.work, Sample.workTitle) }
    private var study: Source { source(Sample.study, Sample.studyTitle, account: Sample.other) }
    private var holiday: Source {
        source(Sample.holiday, Sample.holidayTitle, account: Sample.subscriptions, writable: false)
    }

    @Test("只展示可写来源，保留同名目标和账号的独立身份")
    func distinctTargets() throws {
        let second = source(Sample.study, Sample.workTitle, account: Sample.other)
        let directory = try Directory([work, second, holiday])
        #expect(Set(directory.targets.map(\.id)) == [Sample.work, Sample.study])
        #expect(Set(directory.accounts.map(\.id)) == [Sample.main, Sample.other])
        #expect(Set(directory.targets.map(\.label)).count == directory.targets.count)
        #expect(Set(directory.accounts.map(\.label)).count == directory.accounts.count)
    }

    @Test("拒绝重复或非法标识、空白和超长的来源名称")
    func badSources() {
        let longLabel = String(repeating: "a", count: MeetingPolicy.fieldLimit + 1)
        let malformed = [source("", Sample.workTitle), source("bad\nid", Sample.workTitle),
                         Source(id: Sample.study, label: " "), Source(id: Sample.study, label: longLabel)]
        for bad in malformed + [work] {
            #expect(throws: (any Error).self) { try Directory([work, bad]) }
        }
    }

    @Test("同名匹配仅列出两侧唯一的可写项目或文件夹，保留手动指定的目标")
    func matching() throws {
        let directory = try Directory([work, study, holiday])
        let local = Project(id: Sample.project, origin: .local, name: Sample.workTitle, fullName: Sample.workTitle)
        let folder = Project(id: Sample.study, origin: .omniFocus, name: "design", fullName: "部门 › design", isFolder: true)
        let readOnly = Project(id: Sample.holiday, origin: .local, name: Sample.holidayTitle, fullName: Sample.holidayTitle)
        let candidates = [local, folder, readOnly]
        #expect(directory.matching(candidates, existing: [:]) == [local.id: Sample.work, folder.id: Sample.study])
        let override = [local.id: Sample.study]
        #expect(directory.matching(candidates, existing: override) == [folder.id: Sample.study])

        let twin = Project(id: Sample.other, origin: .omniFocus, name: Sample.studyTitle, fullName: Sample.studyTitle)
        #expect(directory.matching([twin, folder], existing: [:]).isEmpty)
        let sameNames = try Directory([work, source(Sample.study, Sample.workTitle, account: Sample.other)])
        #expect(sameNames.matching([local], existing: [:]).isEmpty)
    }

    @Test("新日历名称去掉首尾空白并在所选账号内检查重名")
    func calendarName() throws {
        let directory = try Directory([work, study, holiday])
        let name = try directory.checkedName("  design  ", accountID: Sample.main)
        #expect(name == "design")
        let tooLong = String(repeating: "a", count: PlanPolicy.maxFacet + 1)
        for invalid in [" ", "bad\nname", tooLong, "  DESIGN "] {
            #expect(throws: (any Error).self) { try directory.checkedName(invalid, accountID: Sample.other) }
        }
        #expect(throws: (any Error).self) { try directory.checkedName(name, accountID: Sample.subscriptions) }
    }

    @Test("委托日历能接收写入，但不能用于新建其他日历")
    func delegatedAccount() throws {
        var delegated = work
        delegated.canCreate = false
        let directory = try Directory([delegated, study])
        #expect(directory.labels[delegated.id] != nil)
        #expect(directory.accounts.map(\.id) == [Sample.other])
        #expect(throws: Problem.self) { try directory.checkedName(Sample.studyTitle, accountID: Sample.main) }
    }

    @Test("默认日历与单项映射都须可写，目标失效时拒绝保存")
    func validateTargets() throws {
        let directory = try Directory([work, study, holiday])
        var config = CalendarSyncConfig()
        config.enabled = true
        config.defaultCalendarID = Sample.work
        config.mappings = [Sample.project: Sample.study]
        try directory.check(config)
        let lost = try Directory([work])
        #expect(throws: (any Error).self) { try lost.check(config) }
        config.defaultCalendarID = Sample.holiday
        #expect(throws: (any Error).self) { try directory.check(config) }
        config.defaultCalendarID = Sample.work
        config.origins = []
        #expect(throws: (any Error).self) { try directory.check(config) }
    }

    @Test("保留未选来源和当前范围外的原规则，不提交已隐藏的草稿修改")
    func preserveInactive() throws {
        let directory = try Directory([work])
        let local = Project(id: Sample.project, origin: .local, name: Sample.workTitle, fullName: Sample.workTitle)
        let other = LibraryFormat.sha(Data(Sample.study.utf8))
        let hidden = LibraryFormat.sha(Data(Sample.holiday.utf8))
        let folder = Project(id: other, origin: .omniFocus, name: Sample.studyTitle, fullName: Sample.studyTitle, isFolder: true)
        var saved = CalendarSyncConfig()
        saved.enabled = true
        saved.origins = [.local, .omniFocus]
        saved.mappings = [other: Sample.study, hidden: Sample.holiday]
        var draft = saved
        draft.origins = [.local]
        draft.mappings = [local.id: Sample.work, other: Sample.work]
        let result = try directory.prepare(draft, saved: saved, projects: [local, folder])
        #expect(result.retained == saved.mappings.count)
        #expect(result.config.mappings == [local.id: Sample.work, other: Sample.study, hidden: Sample.holiday])
        draft.mappings = saved.mappings
        #expect(throws: Problem.self) { try directory.prepare(draft, saved: saved, projects: [local, folder]) }
        draft.origins = saved.origins
        #expect(throws: Problem.self) { try directory.prepare(draft, saved: saved, projects: [local, folder]) }
    }

    @Test("读写目标使用相同的账户和日历重名序号，读取区的只读条目也参与编号")
    func matchingReadLabels() throws {
        let duplicate = source(Sample.holiday, Sample.workTitle, writable: false)
        let sources = [work, study, duplicate]
        let accounts = try CalendarReadAccount.groups(sources)
        let directory = try Directory(sources)
        for account in accounts {
            #expect(directory.accounts.first { $0.id == account.id }?.label == account.name)
            for row in account.rows where row.source.writable {
                #expect(directory.labels[row.id] == account.name + PlanCalendarLayout.separator + row.name)
            }
        }
    }

    @Test("预览列出已完成、已过期和待核对的关联，跨日历移动按新目标统计")
    func disclosure() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = CalendarSyncStore(home: home)
        let day = try WeekPolicy.decode(Sample.day)
        let prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.previousDay, to: day))
        let start = try #require(Sample.start.exactDate(on: prior))
        let span = DateInterval(start: start, duration: Sample.duration)
        let finished = PlanItem(title: Sample.workTitle, status: .done, completed: prior)
        let late = PlanItem(title: Sample.workTitle, planned: prior, plannedClock: Sample.start)
        let pending = PlanItem(title: Sample.workTitle, planned: day, plannedClock: Sample.start)
        let detached = PlanItem(title: Sample.workTitle, planned: day, plannedClock: Sample.start)
        let cancelled = PlanItem(title: Sample.workTitle, status: .cancelled, planned: day, plannedClock: Sample.start)
        let earlier = PlanItem(title: Sample.workTitle, planned: prior, plannedClock: Sample.start)
        let today = PlanItem(title: Sample.workTitle, planned: day, plannedClock: Sample.start)
        let tasks = [finished, late, pending, detached, cancelled, earlier, today]
        let initial = try store.read()
        var archive = initial.value
        for task in [finished, late, pending, detached, cancelled] {
            let draft = CalendarEventDraft(token: UUID(), calendarID: Sample.work, interval: span,
                                           title: CalendarSyncPolicy.busyTitle)
            var link = CalendarSyncLink(item: task, draft: draft)
            if task.id != pending.id {
                try link.adopt(.init(token: draft.token, eventID: UUID().uuidString, calendarID: draft.calendarID,
                                     interval: span, titleHash: draft.titleHash))
            }
            if task.id == detached.id { link.status = .detached }
            archive.links[task.reviewIdentity] = link
        }
        let saved = try store.save(archive, replacing: initial)
        let directory = try Directory([work, study])
        var config = CalendarSyncConfig(enabled: true, automatic: true, includeTitles: true,
                                        defaultCalendarID: Sample.study)
        func scope(_ rules: CalendarSyncConfig) throws -> CalendarWriteScope {
            let page = try CalendarTaskProjection(items: tasks, preferences: .init(), catalog: nil,
                                                  omniEnabled: false, config: rules)
            return try CalendarWriteScope(projection: page, items: tasks, config: rules, directory: directory,
                                          snapshot: saved, day: day)
        }
        var expected = CalendarWriteScope.Exposure(new: 1, linked: 3, historical: 3, moving: 3, pending: 1)
        let automatic = try scope(config)
        #expect(automatic.targets == [Sample.study: expected])
        config.automatic = false
        expected.new += 1
        #expect(try scope(config).targets == [Sample.study: expected])
        try automatic.verify(store.read())
        let changed = try store.save(archive, replacing: saved)
        #expect(throws: Problem.self) { try automatic.verify(changed) }
    }

    @Test("仅历史关联也披露目标，失效目标和快照外任务不能进入确认页")
    func completedOnly() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = CalendarSyncStore(home: home)
        let day = try WeekPolicy.decode(Sample.day)
        let prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.previousDay, to: day))
        let item = PlanItem(title: Sample.workTitle, status: .done, completed: prior)
        let span = DateInterval(start: try #require(Sample.start.exactDate(on: prior)), duration: Sample.duration)
        let draft = CalendarEventDraft(token: UUID(), calendarID: Sample.work, interval: span,
                                       title: CalendarSyncPolicy.busyTitle)
        var link = CalendarSyncLink(item: item, draft: draft)
        try link.adopt(.init(token: draft.token, eventID: UUID().uuidString, calendarID: draft.calendarID,
                             interval: span, titleHash: draft.titleHash))
        let initial = try store.read()
        var archive = initial.value
        archive.links[item.reviewIdentity] = link
        let saved = try store.save(archive, replacing: initial)
        let config = CalendarSyncConfig(enabled: true, automatic: true, includeTitles: true,
                                        defaultCalendarID: Sample.study)
        let page = try CalendarTaskProjection(items: [item], preferences: .init(), catalog: nil,
                                              omniEnabled: false, config: config)
        func review(_ items: [PlanItem], _ targets: [Source]) throws -> CalendarWriteScope {
            try CalendarWriteScope(projection: page, items: items, config: config, directory: Directory(targets),
                                   snapshot: saved, day: day)
        }
        let scope = try review([item], [work, study])
        #expect(scope.targets == [Sample.study: CalendarWriteScope.Exposure(linked: 1, historical: 1, moving: 1)])
        #expect(throws: Problem.self) { try review([item], [work]) }
        #expect(throws: Problem.self) { try review([], [work, study]) }
    }
}
