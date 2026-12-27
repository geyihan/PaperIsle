import Foundation
import os
import Testing
@testable import PaperIsle

@MainActor
@Suite("Apple 日历扩展的授权与本机选择")
struct AppleCalendarSettingsTests {
    private typealias Feed = CalendarBusyFeed

    private enum Sample {
        static let primary = "calendar-a", secondary = "calendar-b", missing = "calendar-c"
        static let label = "样例日历"
        static let blue = "#164ADC", green = "#169863"
        static let invalidColors = ["", "#12345", "#1234567", "#G12345", "#１２３４５６"]
        static let invalidIDs = ["", missing, "bad\nid"]
        static let queries = ["Apple 日历", "时间网格"]
        static let one = 1
    }

    @MainActor
    private final class Fixture {
        let defaults: UserDefaults
        let notifications = NotificationCenter()
        let changes = OSAllocatedUnfairLock(initialState: Int.zero)
        var readable = false
        var grant = true
        var requests = Int.zero
        var listings = Int.zero
        var beforeReply: (() -> Void)?
        var sources = [Feed.Source(id: Sample.primary, label: Sample.label),
                       Feed.Source(id: Sample.secondary, label: Sample.label)]

        init(defaults: UserDefaults) { self.defaults = defaults }

        var count: Int { changes.withLock { $0 } }
        var saved: [String: String]? { defaults.dictionary(forKey: Feed.selectionKey) as? [String: String] }

        func window() -> CalendarIntegration {
            CalendarIntegration(defaults: defaults, readable: { self.readable }, request: {
                self.requests += Sample.one
                await Task.yield()
                self.beforeReply?()
                self.readable = self.grant
                return self.grant
            }, sources: {
                self.listings += Sample.one
                return self.sources
            }, notifications: notifications)
        }
    }

    private func isolated(_ run: (Fixture) async throws -> Void) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let observer = fixture.notifications.addObserver(forName: Feed.refresh, object: nil, queue: nil) {
            [changes = fixture.changes] _ in changes.withLock { $0 += Sample.one }
        }
        defer { fixture.notifications.removeObserver(observer) }
        try await run(fixture)
    }

    @Test func preferencesExposeTheCalendarExtensionAndGridSearch() {
        #expect(PreferencesPage.appleCalendar.info.group == .extensions)
        for query in Sample.queries {
            #expect(PreferencesPage.matching(query).contains(.appleCalendar))
        }
    }

    @Test func inactiveSettingsAndDeniedAccessNeverListOrPersistSources() async throws {
        try await isolated { fixture in
            fixture.grant = false
            let model = fixture.window()
            #expect(!model.state.enabled && model.state.selection.isEmpty && !model.editing)
            #expect(fixture.requests == .zero && fixture.listings == .zero)
            model.disable()
            await model.begin()
            #expect(fixture.requests == Sample.one && fixture.listings == .zero)
            #expect(!model.state.enabled && !model.editing && model.choices.isEmpty)
            #expect(model.issue != nil && fixture.count == .zero)
            #expect(fixture.defaults.object(forKey: Feed.preference) == nil && fixture.saved == nil)
        }
    }

    @Test func authorizationChangesRefreshThePageWithoutImplicitlyReadingCalendars() async throws {
        try await isolated { fixture in
            fixture.grant = false
            let model = fixture.window()
            await model.begin()
            try #require(model.issue != nil && !model.authorized)
            fixture.readable = true
            model.reload()
            #expect(model.issue == nil && model.authorized && !model.state.enabled)
            #expect(fixture.listings == .zero && fixture.count == .zero)
            await model.begin()
            model.choose(Sample.primary, enabled: true)
            model.save()
            let saved = model.state
            let reads = fixture.listings
            fixture.readable = false
            model.reload()
            #expect(!model.authorized && model.state == saved)
            fixture.readable = true
            model.reload()
            #expect(model.authorized && model.state == saved && fixture.listings == reads)
        }
    }

    @Test func invalidSavedTypesAndInvalidSourceListsCannotGrantAccess() async throws {
        try await isolated { fixture in
            let defaults = fixture.defaults
            defaults.set(Sample.one, forKey: Feed.preference)
            defaults.set([Sample.primary: Sample.blue, Sample.secondary: "", "": Sample.green], forKey: Feed.selectionKey)
            let previous = fixture.window()
            #expect(!previous.state.enabled && previous.state.selection == [Sample.primary: Sample.blue])
            defaults.set(true, forKey: Feed.preference)
            defaults.set(Sample.missing, forKey: Feed.revisionKey)
            fixture.readable = true
            let model = fixture.window()
            try #require(!model.state.enabled)
            let source = try #require(fixture.sources.first)
            let oversized = String(repeating: "a", count: MeetingPolicy.identifierLimit + Sample.one)
            for list in [[], [source, source], [Feed.Source(id: oversized, label: Sample.label)],
                         [Feed.Source(id: Sample.primary, label: "")]] {
                fixture.sources = list
                await model.begin()
                #expect(!model.state.enabled && !model.editing && model.issue != nil)
            }
            #expect(defaults.string(forKey: Feed.revisionKey) == Sample.missing)
            #expect(fixture.count == .zero && fixture.requests == .zero)
        }
    }

    @Test func selectionLimitIsEnforcedAndNoUnavailableCalendarIsSilentlySaved() async throws {
        try await isolated { fixture in
            fixture.readable = true
            fixture.sources = (0...MeetingPolicy.maxCalendars).map { Feed.Source(id: String($0), label: Sample.label) }
            let model = fixture.window()
            await model.begin()
            try #require(model.editing)
            for source in fixture.sources { model.choose(source.id, enabled: true) }
            #expect(model.selected.count == MeetingPolicy.maxCalendars && model.issue != nil)
            let excluded = try #require(fixture.sources.last)
            #expect(model.selected[excluded.id] == nil)
            fixture.sources.removeFirst()
            model.save()
            #expect(model.issue != nil && !model.state.enabled && fixture.saved == nil)
            #expect(fixture.count == .zero)
        }
    }

    @Test func losingPermissionWhileEditingPreservesThePersistedSelection() async throws {
        try await isolated { fixture in
            fixture.readable = true
            let original = [Sample.primary: Sample.blue]
            fixture.defaults.set(original, forKey: Feed.selectionKey)
            fixture.defaults.set(true, forKey: Feed.preference)
            let model = fixture.window()
            await model.begin()
            try #require(model.editing)
            model.color(Sample.primary, hex: Sample.green)
            fixture.readable = false
            model.save()
            #expect(model.issue != nil && !model.editing && model.choices.isEmpty)
            #expect(fixture.saved == original && fixture.count == .zero && fixture.requests == .zero)
            model.disable()
            #expect(!model.state.enabled && fixture.count == Sample.one && fixture.saved == original)
        }
    }

    @Test func onlyValidChosenIdentitiesAndColorsAreCommitted() async throws {
        try await isolated { fixture in
            let model = fixture.window()
            await model.begin()
            try #require(model.editing && !model.state.enabled)
            #expect(Set(model.choices.map(\.id)) == Set(fixture.sources.map(\.id)))
            for id in Sample.invalidIDs {
                model.choose(id, enabled: true)
                model.color(id, hex: Sample.blue)
            }
            model.color(Sample.secondary, hex: Sample.green)
            #expect(model.selected.isEmpty)
            model.save()
            #expect(model.issue != nil && !model.state.enabled && fixture.saved == nil)
            #expect(fixture.count == .zero)
            model.choose(Sample.primary, enabled: true)
            model.color(Sample.primary, hex: Sample.blue)
            for invalid in Sample.invalidColors {
                model.color(Sample.primary, hex: invalid)
                #expect(model.selected[Sample.primary] == Sample.blue)
            }
            model.choose(Sample.secondary, enabled: true)
            model.choose(Sample.secondary, enabled: false)
            #expect(fixture.saved == nil && !model.state.enabled)
            model.save()
            let expected = [Sample.primary: Sample.blue]
            #expect(!model.editing && model.state.enabled && model.state.selection == expected)
            #expect(fixture.defaults.bool(forKey: Feed.preference) && fixture.saved == expected)
            #expect(fixture.count == Sample.one && model.state.revision != nil)
        }
    }

    @Test func disableKeepsSavedColorsAndReenablingRestoresWithoutPrompt() async throws {
        try await isolated { fixture in
            let window = fixture.window()
            await window.begin()
            window.choose(Sample.primary, enabled: true)
            window.color(Sample.primary, hex: Sample.green)
            window.save()
            let saved = try #require(window.state.revision)
            let next = fixture.window()
            try #require(next.state.enabled && next.state.revision == saved)
            await next.begin()
            try #require(next.editing)
            next.color(Sample.primary, hex: Sample.blue)
            next.cancel()
            #expect(next.state.selection[Sample.primary] == Sample.green && next.state.revision == saved)
            #expect(fixture.count == Sample.one)
            next.disable()
            let disabled = try #require(next.state.revision)
            #expect(disabled != saved && !next.state.enabled && !fixture.defaults.bool(forKey: Feed.preference))
            #expect(fixture.saved == [Sample.primary: Sample.green])
            let notifications = fixture.count
            #expect(notifications == Sample.one + Sample.one)
            next.disable()
            #expect(next.state.revision == disabled && fixture.count == notifications)
            let reopened = fixture.window()
            try #require(!reopened.state.enabled && reopened.state.selection == next.state.selection)
            await reopened.begin()
            #expect(reopened.state.enabled && !reopened.editing && reopened.state.revision != disabled)
            #expect(fixture.requests == Sample.one && fixture.count == notifications + Sample.one)
        }
    }

    @Test func cancelledPermissionReplyCannotOpenEditorOrActivateADormantSelection() async throws {
        try await isolated { fixture in
            let retained = [Sample.primary: Sample.blue]
            fixture.defaults.set(retained, forKey: Feed.selectionKey)
            let model = fixture.window()
            fixture.beforeReply = { [weak model] in model?.cancel() }
            await model.begin()
            #expect(fixture.requests == Sample.one && fixture.readable)
            #expect(!model.editing && !model.state.enabled && model.choices.isEmpty)
            #expect(fixture.listings == .zero && fixture.count == .zero)
            #expect(fixture.saved == retained && !fixture.defaults.bool(forKey: Feed.preference))
        }
    }

    @Test func olderEditorCannotUndoDisableOrOverwriteIdenticalRegrant() async throws {
        try await isolated { fixture in
            fixture.readable = true
            let original = [Sample.primary: Sample.green]
            // A legacy capacity preference has no edit revision.
            fixture.defaults.set(original, forKey: Feed.selectionKey)
            fixture.defaults.set(true, forKey: Feed.preference)
            let editor = fixture.window(), peer = fixture.window()
            try #require(editor.state.enabled && editor.state.selection == original)
            await editor.begin()
            try #require(editor.editing)
            editor.color(Sample.primary, hex: Sample.blue)
            peer.disable()
            let stopped = try #require(peer.state.revision)
            editor.save()
            let disabled = fixture.window()
            #expect(!disabled.state.enabled && disabled.state.revision == stopped)
            #expect(fixture.saved == original && fixture.count == Sample.one)

            await peer.begin()
            let other = fixture.window()
            await other.begin()
            try #require(other.editing && other.state.enabled)
            other.choose(Sample.secondary, enabled: true)
            peer.disable()
            await peer.begin()
            let restored = try #require(peer.state.revision)
            let priorCount = fixture.count
            other.save()
            let reopened = fixture.window()
            #expect(reopened.state.enabled && reopened.state.revision == restored)
            #expect(fixture.saved == original && fixture.count == priorCount)
        }
    }
}
