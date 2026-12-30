import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct SettingsSnapshotTests {
    private let document = EntryKey(library: UUID(), document: UUID())

    private func state() -> LocalState {
        var extensions = ExtensionPreferences()
        extensions.set(.omniFocus, enabled: true)
        return LocalState(
            mounts: [Mount(id: UUID(), path: "/private/paperisle-fixture", mode: .readOnly)],
            favorites: [document], last: document, examples: false, serif: true,
            extensions: extensions, writingTabs: .disabled,
            visits: [RecentVisit(key: document, date: .now, count: 1)])
    }

    @Test func roundTripContainsOnlySafePreferences() throws {
        let source = state()
        let data = try SettingsSnapshot(state: source).encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("mounts"))
        #expect(!text.contains("favorites"))
        #expect(!text.contains("extensions"))
        #expect(!text.contains("writingTabs"))
        #expect(!text.contains("visits"))

        let decoded = try SettingsSnapshot.decodeValidated(data, against: source)
        #expect(decoded == SettingsSnapshot(state: source))
    }

    @Test func applyingSnapshotPreservesExcludedFields() throws {
        let source = state()
        var desired = source
        desired.examples.toggle()
        desired.serif.toggle()
        desired.lastFocus = false
        let applied = SettingsSnapshot(state: desired).applying(to: source)
        #expect(applied.examples == desired.examples)
        #expect(applied.serif == desired.serif)
        #expect(applied.lastFocus == desired.lastFocus)
        #expect(applied.mounts == source.mounts)
        #expect(applied.favorites == source.favorites)
        #expect(applied.last == source.last)
        #expect(applied.extensions == source.extensions)
        #expect(applied.writingTabs == source.writingTabs)
        #expect(applied.visits == source.visits)
    }

    @Test func previewReportsChangedSectionsWithoutValues() throws {
        let source = state()
        var desired = source
        desired.examples.toggle()
        desired.appearance = .firstRun
        let preview = SettingsSnapshot(state: desired).preview(against: source)
        #expect(preview.changedSections == [.general, .appearance])
        #expect(preview.changedCount == 2)
    }

    @Test func rejectsMalformedUnknownVersionAndOversizedInput() throws {
        #expect(throws: Problem.self) {
            try SettingsSnapshot.decodeValidated(Data("[]".utf8))
        }
        #expect(throws: Problem.self) {
            try SettingsSnapshot.decodeValidated(Data("{\"schemaVersion\":1,\"unknown\":true}".utf8))
        }
        #expect(throws: Problem.self) {
            try SettingsSnapshot.decodeValidated(Data("{\"schemaVersion\":2,\"general\":{},\"appearance\":{},\"navigation\":{}}".utf8))
        }
        #expect(throws: Problem.self) {
            try SettingsSnapshot.decodeValidated(Data(repeating: 0, count: SettingsSnapshotPolicy.maxBytes + 1))
        }
    }
}
