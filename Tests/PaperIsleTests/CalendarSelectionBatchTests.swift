import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("Apple 日历批量选择、原色和工时设置")
struct CalendarSelectionBatchTests {
    private typealias Feed = CalendarBusyFeed

    private enum Sample {
        static let work = "work", personal = "personal", missing = "removed"
        static let blue = "#3578CC", orange = "#E68636", purple = "#8643AC", green = "#249878"
        static let original = [work: blue, personal: orange]
        static let label = "样例日历"
        static let account = "样例账户", workID = "account-a", personalID = "account-b"
        static let calendar = "会议", course = "课程", project = "项目", extra = "supplement"
        static let invalid = "bad\nfield"
        static let pair = 2

        static func source(_ id: String, _ hex: String) -> Feed.Source {
            var source = Feed.Source(id: id, label: label)
            source.color = PlaceRGB(hex)
            return source
        }
    }

    @MainActor
    private final class Fixture {
        let defaults: UserDefaults
        let notifications = NotificationCenter()
        var directory = [Sample.source(Sample.work, Sample.blue), Sample.source(Sample.personal, Sample.orange)]

        init(_ defaults: UserDefaults) { self.defaults = defaults }

        var saved: Feed.Settings { Feed.settings(in: defaults) }
        var ids: [String] { directory.map(\.id) }

        func editor() async -> CalendarIntegration {
            let model = CalendarIntegration(defaults: defaults, readable: { true }, request: { false },
                                            sources: { self.directory }, notifications: notifications)
            await model.begin()
            return model
        }
    }

    private func isolated(_ run: (Fixture) async throws -> Void) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await run(Fixture(defaults))
    }

    @Test("账户同名时分组独立，搜索结果批量选择不影响隐藏项")
    func accountSelection() async throws {
        try await isolated { fixture in
            func source(_ id: String, _ accountID: String, _ name: String) -> Feed.Source {
                Feed.Source(id: id, label: name, accountID: accountID, account: Sample.account, title: name)
            }
            fixture.directory = [
                source(Sample.work, Sample.workID, Sample.calendar),
                source(Sample.personal, Sample.personalID, Sample.calendar),
                source(Sample.extra, Sample.workID, Sample.course),
                source(Sample.project, Sample.workID, Sample.calendar)
            ]
            let model = await fixture.editor()
            let groups = model.accounts
            try #require(groups.count == Sample.pair && Set(groups.map(\.name)).count == Sample.pair)
            let same = try #require(groups.first(where: { $0.ids.contains(Sample.work) }))
            #expect(same.id == Sample.workID)
            let reordered = try CalendarReadAccount.groups(Array(fixture.directory.reversed()))
            #expect(groups.map(\.name) == reordered.map(\.name))
            #expect(groups.map(\.id) == reordered.map(\.id))
            #expect(Set(same.rows.map(\.name)).count == same.rows.count)
            #expect(same.matching(Sample.account)?.ids == same.ids && same.matching(Sample.missing) == nil)
            let work = try #require(same.matching(Sample.calendar))
            #expect(Set(work.ids) == [Sample.work, Sample.project])
            let visible = groups.compactMap { $0.matching(Sample.calendar) }.flatMap(\.ids)
            model.choose(Sample.extra, enabled: true)
            model.choose(visible, enabled: true)
            #expect(Set(model.selected.keys) == Set(fixture.ids))
            model.choose(work.ids, enabled: false)
            #expect(Set(model.selected.keys) == [Sample.extra, Sample.personal])
            model.cancel()
            #expect(model.accounts.isEmpty && !fixture.saved.enabled)
        }
    }

    @Test("无效来源元数据不能打开日历选择，损坏的启用标记不能恢复读写")
    func invalidMetadataAndGrant() async throws {
        try await isolated { fixture in
            let original = try #require(fixture.directory.first)
            for field in [\Feed.Source.accountID, \.account, \.title] {
                var source = original
                source[keyPath: field] = Sample.invalid
                fixture.directory = [source]
                let model = await fixture.editor()
                #expect(!model.editing && model.accounts.isEmpty && model.issue != nil)
            }
            fixture.directory = [
                Feed.Source(id: Sample.work, label: Sample.calendar, accountID: Sample.workID, account: Sample.account),
                Feed.Source(id: Sample.extra, label: Sample.course, accountID: Sample.workID, account: Sample.project)
            ]
            let ambiguous = await fixture.editor()
            #expect(!ambiguous.editing && ambiguous.accounts.isEmpty && ambiguous.issue != nil)
            fixture.defaults.set(true, forKey: Feed.preference)
            fixture.defaults.set(Sample.original, forKey: Feed.selectionKey)
            fixture.defaults.set(Sample.invalid, forKey: Feed.grantKey)
            #expect(!fixture.saved.enabled && fixture.saved.grant == nil)
        }
    }

    @Test("同名日历按标识全选，重新勾选保留草稿，仅对指定日历恢复原色")
    func originalColorsAndDraft() async throws {
        try await isolated { fixture in
            let model = await fixture.editor()
            model.choose(fixture.ids, enabled: true)
            try #require(model.selected == Sample.original && model.displayOnly.isEmpty)
            model.color(Sample.work, hex: Sample.purple)
            model.color(Sample.personal, hex: Sample.green)
            model.setBusy(Sample.personal, enabled: false)
            model.choose([Sample.personal], enabled: false)
            #expect(model.selected == [Sample.work: Sample.purple])
            model.choose(fixture.ids, enabled: true)
            #expect(model.selected == [Sample.work: Sample.purple, Sample.personal: Sample.green])
            #expect(model.displayOnly == [Sample.personal])
            model.resetColors([Sample.personal])
            #expect(model.selected == [Sample.work: Sample.purple, Sample.personal: Sample.orange])
            #expect(model.displayOnly == [Sample.personal])
            #expect(!fixture.saved.enabled && fixture.saved.selection.isEmpty)
            model.choose(fixture.ids, enabled: false)
            #expect(model.selected.isEmpty)
            model.save()
            #expect(model.issue != nil && !fixture.saved.enabled)
        }
    }

    @Test("旧版颜色按原设置全部计入工时，改为仅显示后关闭和恢复仍保留选择")
    func migrationAndReenable() async throws {
        try await isolated { fixture in
            let legacy = [Sample.work: Sample.green, Sample.personal: Sample.purple]
            fixture.defaults.set(legacy, forKey: Feed.selectionKey)
            fixture.defaults.set(true, forKey: Feed.preference)
            let model = await fixture.editor()
            try #require(model.selected == legacy && model.displayOnly.isEmpty)
            model.setBusy(Sample.personal, enabled: false)
            model.save()
            #expect(fixture.saved.enabled && fixture.saved.selection == legacy)
            #expect(fixture.saved.displayOnly == [Sample.personal])
            model.disable()
            #expect(!fixture.saved.enabled && fixture.saved.displayOnly == [Sample.personal])
            let disabledGrant = try #require(fixture.saved.grant)
            let reopened = await fixture.editor()
            try #require(reopened.state.enabled && !reopened.editing)
            let renewedGrant = try #require(reopened.state.grant)
            #expect(renewedGrant != disabledGrant)
            #expect(reopened.state.selection == legacy && reopened.state.displayOnly == [Sample.personal])
            await reopened.begin()
            try #require(reopened.editing && reopened.displayOnly == [Sample.personal])
            reopened.setBusy(Sample.personal, enabled: true)
            reopened.save()
            #expect(fixture.saved.displayOnly.isEmpty && fixture.saved.selection == legacy)
            #expect(fixture.saved.grant == renewedGrant)
        }
    }

    @Test("损坏或越界的仅显示规则暂停读取，避免旧配置被当作全部扣时")
    func invalidDisplayOnlySettings() async throws {
        try await isolated { fixture in
            fixture.defaults.set(Sample.original, forKey: Feed.selectionKey)
            fixture.defaults.set(true, forKey: Feed.preference)
            let invalid: [Any] = [Sample.personal, [Sample.missing], [Sample.work, Sample.work]]
            for value in invalid {
                fixture.defaults.set(value, forKey: Feed.displayOnlyKey)
                let saved = fixture.saved
                #expect(!saved.enabled && saved.selection.isEmpty && saved.displayOnly.isEmpty)
            }
        }
    }

    @Test("保存前失去部分来源时不落盘新颜色和扣时规则")
    func removedSource() async throws {
        try await isolated { fixture in
            let model = await fixture.editor()
            model.choose(fixture.ids, enabled: true)
            model.setBusy(Sample.work, enabled: false)
            model.save()
            let before = fixture.saved
            try #require(before.enabled && before.displayOnly == [Sample.work])
            await model.begin()
            model.color(Sample.work, hex: Sample.green)
            model.setBusy(Sample.work, enabled: true)
            fixture.directory.removeAll { $0.id == Sample.personal }
            model.save()
            #expect(model.issue != nil && fixture.saved == before)
        }
    }

    @Test("批次中含未知标识或总量超限时保留原草稿，不截断选择")
    func rejectsWholeBatch() async throws {
        try await isolated { fixture in
            fixture.directory = (0...MeetingPolicy.maxCalendars).map { Sample.source(String($0), Sample.blue) }
            let first = try #require(fixture.ids.first)
            let last = try #require(fixture.ids.last)
            let model = await fixture.editor()
            model.choose(first, enabled: true)
            model.setBusy(first, enabled: false)
            let initial = [first: Sample.blue]
            for batch in [[last, Sample.missing], fixture.ids] {
                model.choose(batch, enabled: true)
                #expect(model.issue != nil && model.selected == initial)
                #expect(model.displayOnly == [first])
            }
            model.choose([first, Sample.missing], enabled: false)
            #expect(model.selected == initial && model.displayOnly == [first])
            model.choose(Array(fixture.ids.prefix(MeetingPolicy.maxCalendars)), enabled: true)
            #expect(model.selected.count == MeetingPolicy.maxCalendars && model.selected[last] == nil)
            #expect(fixture.saved.selection.isEmpty)
        }
    }

    @Test("仅改动扣时规则也会让旧窗口失效，取消选择后清理对应规则")
    func staleEditorAndPruning() async throws {
        try await isolated { fixture in
            let model = await fixture.editor()
            model.choose(fixture.ids, enabled: true)
            model.save()
            let old = await fixture.editor()
            await model.begin()
            model.setBusy(Sample.personal, enabled: false)
            model.save()
            let saved = fixture.saved
            try #require(saved.displayOnly == [Sample.personal])
            old.color(Sample.work, hex: Sample.green)
            old.save()
            #expect(old.issue != nil && fixture.saved == saved)
            await model.begin()
            model.choose([Sample.personal], enabled: false)
            model.save()
            #expect(fixture.saved.selection == [Sample.work: Sample.blue])
            #expect(fixture.saved.displayOnly.isEmpty)
        }
    }
}
