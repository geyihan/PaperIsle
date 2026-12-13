import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@MainActor struct ExtensionPreferencesTests {
    private enum Fixture {
        static let empty = Data(#"{"folderCount":0,"folders":[],"projectCount":0,"projects":[],"tagCount":0,"tags":[],"count":0,"items":[]}"#.utf8)
        static let foreground = Data(#"{"enabled":["omniFocus"],"refresh":5}"#.utf8)
        static let bad = [
            #"{"enabled":["omniFocus"],"refresh":-1}"#,
            #"{"enabled":["unknown"],"refresh":5}"#,
            #"{"enabled":["omniFocus","omniFocus"],"refresh":15}"#,
            #"{"enabled":[],"refresh":30}"#,
            #"{"enabled":[],"refresh":0,"background":true}"#,
            #"{"enabled":["omniFocus"],"refresh":0,"background":true}"#,
            #"{"enabled":["omniFocus"],"refresh":30,"background":null}"#,
            #"{"enabled":["omniFocus"],"refresh":5,"background":1}"#,
            #"{"enabled":["omniFocus"],"refresh":15,"background":"true"}"#,
            #"{"enabled":["omniFocus"]}"#, #"{"enabled":true,"refresh":5}"#, "[]"
        ]
    }

    @Test func oldTimedPreferenceGrantsOnlyForegroundReads() throws {
        let legacy = try JSONDecoder().decode(ExtensionPreferences.self, from: Fixture.foreground)
        #expect(legacy.enabled == [.omniFocus])
        #expect(legacy.refresh == .five)
        #expect(!legacy.background)
        let upgraded = try JSONEncoder().encode(legacy)
        #expect(try JSONDecoder().decode(ExtensionPreferences.self, from: upgraded) == legacy)
    }

    @Test func backgroundConsentRequiresAnEnabledExtensionAndPeriodicInterval() throws {
        var preferences = ExtensionPreferences()
        #expect(throws: Problem.self) { try preferences.setBackground(true) }
        preferences.set(.omniFocus, enabled: true)
        #expect(throws: Problem.self) { try preferences.setBackground(true) }
        #expect(preferences.refresh == .manual && !preferences.background)
        #expect(preferences.refresh.backgroundCadence == .fifteen)
        for cadence in OmniRefresh.allCases where cadence != .manual {
            try preferences.setRefresh(cadence)
            #expect(cadence.backgroundCadence == cadence)
            #expect(!preferences.background)
            try preferences.setBackground(true)
            #expect(preferences.background)
            try preferences.setBackground(false)
            #expect(preferences.refresh == cadence && !preferences.background)
        }
    }

    @Test func backgroundConsentPersistsUntilManualOrDisabledAndNeverReactivatesImplicitly() async throws {
        try await isolated { home in
            let url = home.appending(path: Desktop.settings.lastPathComponent)
            var preferences = ExtensionPreferences()
            preferences.set(.omniFocus, enabled: true)
            try preferences.setRefresh(preferences.refresh.backgroundCadence)
            try preferences.setBackground(true)
            try preferences.setRefresh(.thirty)
            #expect(preferences.background && preferences.refresh == .thirty)
            try LocalState(extensions: preferences).save(to: url)
            #expect(try LocalState.read(from: url).extensions == preferences)
            try preferences.setRefresh(.manual)
            #expect(!preferences.background)
            try preferences.setRefresh(.five)
            #expect(!preferences.background)
            try preferences.setBackground(true)
            preferences.set(.omniFocus, enabled: false)
            #expect(preferences == ExtensionPreferences())
            preferences.set(.omniFocus, enabled: true)
            try preferences.setRefresh(.five)
            #expect(!preferences.background)
        }
    }

    private func isolated(_ body: (URL) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        try await body(home)
    }

    @Test func legacyAndInvalidSettingsDoNotEnableAutomationOrDiscardLibraries() async throws {
        try await isolated { home in
            let url = home.appending(path: Desktop.settings.lastPathComponent)
            let mount = Mount(id: UUID(), path: home.path, mode: .readOnly)
            try LocalState(mounts: [mount]).save(to: url)
            let previous = try LocalState.read(from: url)
            #expect(previous.extensions == nil)
            var data = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            for bad in Fixture.bad {
                data["extensions"] = try JSONSerialization.jsonObject(with: Data(bad.utf8))
                try JSONSerialization.data(withJSONObject: data).write(to: url)
                let value = try LocalState.read(from: url)
                #expect(value.mounts == [mount])
                #expect(value.extensions == ExtensionPreferences())
            }
        }
    }

    @Test func activationAndTimerAreIndependentAndPersistPerMachine() async throws {
        try await isolated { home in
            let url = home.appending(path: Desktop.settings.lastPathComponent)
            var options = ExtensionPreferences()
            #expect(!OmniPlanSync.Trigger.manual.permitted(options))
            #expect(throws: Problem.self) { try options.setRefresh(.five) }
            options.set(.omniFocus, enabled: true)
            #expect(OmniPlanSync.Trigger.manual.permitted(options))
            #expect(!OmniPlanSync.Trigger.automatic.permitted(options))
            try options.setRefresh(.fifteen)
            try LocalState(extensions: options).save(to: url)
            #expect(try LocalState.read(from: url).extensions == options)
            #expect(OmniPlanSync.Trigger.automatic.permitted(options))
            options.set(.omniFocus, enabled: false)
            try LocalState(extensions: options).save(to: url)
            #expect(try LocalState.read(from: url).extensions == ExtensionPreferences())
            options.set(.omniFocus, enabled: true)
            #expect(options.refresh == .manual)
        }
    }

    @Test func periodicReadsRespectIntervalAndClockChanges() throws {
        let now = Date()
        #expect(!OmniRefresh.manual.isDue(lastAttempt: nil, now: now))
        for cadence in OmniRefresh.allCases where cadence != .manual {
            let interval = try #require(cadence.interval)
            #expect(cadence.isDue(lastAttempt: nil, now: now))
            #expect(!cadence.isDue(lastAttempt: now, now: now.addingTimeInterval(interval - 1)))
            #expect(cadence.isDue(lastAttempt: now, now: now.addingTimeInterval(interval)))
            #expect(cadence.isDue(lastAttempt: now.addingTimeInterval(interval), now: now))
        }
    }

    @Test func disabledAndManualOnlyBlockRemoteCallsBeforeRead() async throws {
        try await isolated { home in
            let store = PlanStore(home: home)
            let reader = OmniPlanReader {
                Issue.record("读取权限被绕过")
                return Fixture.empty
            }
            var options = ExtensionPreferences()
            for mode in [OmniPlanSync.Trigger.manual, .automatic] {
                await #expect(throws: Problem.self) {
                    try await OmniPlanSync.run(mode, store: store, preferences: { options }, reader: reader, links: { [] })
                }
            }
            options.set(.omniFocus, enabled: true)
            await #expect(throws: Problem.self) {
                try await OmniPlanSync.run(.automatic, store: store, preferences: { options }, reader: reader, links: { [] })
            }
            #expect(store.lastSync == nil)
            #expect(!FileManager.default.fileExists(atPath: home.appending(path: PlanArchivePolicy.file).path))
        }
    }

    @Test func changedConsentDiscardsInFlightResponseWithoutTouchingArchive() async throws {
        try await isolated { home in
            let store = PlanStore(home: home)
            var options = ExtensionPreferences()
            options.set(.omniFocus, enabled: true)
            try options.setRefresh(.five)
            let reader = OmniPlanReader { Fixture.empty }
            let output = try await OmniPlanSync.run(.automatic, store: store, preferences: { options },
                                                   reader: reader, links: { [] })
            #expect(output.tasks == 0 && store.catalog != nil)
            await store.syncActivity.waitForComparison()
            let initial = try #require(store.syncActivity.state.latest)
            #expect(initial.source == .automatic && initial.changes.firstRead)
            let url = home.appending(path: PlanArchivePolicy.file)
            let original = try Data(contentsOf: url)
            var checks = 0
            await #expect(throws: CancellationError.self) {
                try await OmniPlanSync.run(.automatic, store: store, preferences: {
                    checks += 1
                    if checks > 1 { options.set(.omniFocus, enabled: false) }
                    return options
                }, reader: reader, links: { Issue.record("停用后不应读取关联"); return [] })
            }
            #expect(checks == 2)
            #expect(store.syncActivity.state.latest?.id == initial.id)
            #expect(try Data(contentsOf: url) == original)
        }
    }
}
