import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("文章访问记录合并与落盘")
struct WorkspaceVisitsTests {
    private let first = EntryKey(library: UUID(), document: UUID())
    private let second = EntryKey(library: UUID(), document: UUID())

    private func isolated(_ body: @MainActor (URL) async throws -> Void) async throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        try await body(WorkspaceFiles(home: home).settings)
    }

    @Test func immediateHistoryAndCoalescedSave() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var state = try LocalState.read(from: url)
            for key in [first, second, first] {
                writer.record(key, state: &state, url: url) { Issue.record($0) }
            }
            #expect(state.last == first)
            #expect(state.visits?.map(\.count) == [2, 1])
            #expect(!FileManager.default.fileExists(atPath: url.path))
            await writer.waitForIdle()
            let disk = try LocalState.read(from: url)
            #expect(disk.last == first)
            #expect(disk.visits == state.visits)
            #expect(disk.appearance == state.appearance)
            writer.record(second, state: &state, url: url) { Issue.record($0) }
            await writer.flushForReload()
            #expect(try LocalState.read(from: url).visits == state.visits)
        }
    }

    @Test func preservesNewerUnrelatedSettingsAndUnknownFields() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var state = LocalState()
            try state.save(to: url)
            writer.record(first, state: &state, url: url) { Issue.record($0) }
            var newer = try LocalState.read(from: url)
            newer.serif = true
            newer.favorites.insert(second)
            let key = "futurePreference"
            let marker = UUID().uuidString
            let data = try JSONEncoder().encode(newer)
            var raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            raw[key] = marker
            try JSONSerialization.data(withJSONObject: raw).write(to: url)
            await writer.flushForReload()
            let disk = try LocalState.read(from: url)
            #expect(disk.visits == state.visits)
            #expect(disk.serif)
            #expect(disk.favorites == newer.favorites)
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            #expect(saved?[key] as? String == marker)
        }
    }

    @Test func revokedGrantCannotBeRestoredByAVisit() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var preferences = ExtensionPreferences()
            preferences.set(.omniFocus, enabled: true)
            var state = LocalState(extensions: preferences)
            try state.save(to: url)
            var errors = [Problem]()
            writer.record(first, state: &state, url: url) { errors.append($0) }
            try LocalState().save(to: url)
            let baseline = try Data(contentsOf: url)
            await writer.flushForReload()
            #expect(errors.count == 1)
            #expect(try Data(contentsOf: url) == baseline)
        }
    }

    @Test func concurrentHistoryChangeCannotBeOverwritten() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var state = LocalState()
            var errors = [Problem]()
            writer.record(first, state: &state, url: url) { errors.append($0) }
            var newer = LocalState(last: second)
            newer.recordVisit(second)
            try newer.save(to: url)
            let baseline = try Data(contentsOf: url)
            await writer.flushForReload()
            #expect(errors.count == 1)
            #expect(try Data(contentsOf: url) == baseline)
        }
    }

    @Test func removedLibraryCannotBeRestoredByAVisit() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            let mount = Mount(id: first.library, path: url.deletingLastPathComponent().path, mode: .editor)
            var state = LocalState(mounts: [mount])
            try state.save(to: url)
            var errors = [Problem]()
            writer.record(first, state: &state, url: url) { errors.append($0) }
            try LocalState().save(to: url)
            let baseline = try Data(contentsOf: url)
            await writer.flushForReload()
            #expect(errors.count == 1)
            #expect(try Data(contentsOf: url) == baseline)
        }
    }

    @Test func explicitSaveAbsorbsPendingOnlyOnSuccess() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var state = LocalState()
            writer.record(first, state: &state, url: url) { Issue.record($0) }
            do {
                let lease = try SettingsWriteLease.acquire(home: url.deletingLastPathComponent())
                defer { withExtendedLifetime(lease) {} }
                #expect(throws: Problem.self) { try writer.saveSettings(state, replacing: state, to: url) }
            }
            await writer.flushForReload()
            #expect(try LocalState.read(from: url).last == first)
            writer.record(second, state: &state, url: url) { Issue.record($0) }
            try writer.saveSettings(state, replacing: state, to: url)
            #expect(try LocalState.read(from: url).visits == state.visits)
            try LocalState().save(to: url)
            await writer.flushForReload()
            #expect(try LocalState.read(from: url).visits == nil)
        }
    }

    @Test("刚点开文章就退出时，不恢复其他进程已移除的挂载")
    func immediateQuitChecksMounts() async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            try LocalState(examples: false).save(to: files.settings)
            return files.settings
        }) { model, url in
            let mount = Mount(id: first.library, path: url.deletingLastPathComponent().path, mode: .editor)
            model.update { $0.mounts = [mount] }
            try #require(model.local.mounts == [mount])
            model.recordReadingVisit(first)
            try LocalState(examples: false, serif: true).save(to: url)
            let baseline = try Data(contentsOf: url)
            model.finishReading()
            #expect(model.errorMessage == SettingsWriteLease.stale.localizedDescription)
            #expect(try Data(contentsOf: url) == baseline)
            await model.articleVisits.flushForReload()
            #expect(try Data(contentsOf: url) == baseline)
        }
    }

    @Test("待写入和后台被拒绝的访问批次均不能借偏好保存覆盖较新历史")
    func explicitSaveChecksHistoryBeforeAndAfterDelayedFailure() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var current = LocalState()
            var errors = [Problem]()
            writer.record(first, state: &current, url: url) { errors.append($0) }
            var newer = LocalState(last: second)
            newer.recordVisit(second)
            try newer.save(to: url)
            let baseline = try Data(contentsOf: url)
            var updated = current
            updated.serif.toggle()
            #expect(throws: Problem.self) { try writer.saveSettings(updated, replacing: current, to: url) }
            await writer.waitForIdle()
            #expect(errors.count == 1)
            #expect(throws: Problem.self) { try writer.saveSettings(updated, replacing: current, to: url) }
            #expect(try Data(contentsOf: url) == baseline)
        }
    }

    @Test("后台已成功写入访问后，退出仍校验其他进程新写入的历史")
    func quitAfterVisitChecksCurrentDiskHistory() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var current = LocalState()
            writer.record(first, state: &current, url: url) { Issue.record($0) }
            await writer.waitForIdle()
            var newer = try LocalState.read(from: url)
            try #require(newer.last == first)
            newer.recordVisit(second)
            try newer.save(to: url)
            #expect(throws: Problem.self) { try writer.saveSettings(current, replacing: current, to: url) }
            #expect(try LocalState.read(from: url).visits == newer.visits)
        }
    }

    @Test("退出与设置保存合并本进程的连续访问，保留收藏与外观")
    func normalPreferenceSaveThenQuit() async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            try LocalState(examples: false, serif: true).save(to: files.settings)
            return files.settings
        }) { model, url in
            model.recordReadingVisit(first)
            model.toggleStar(first)
            model.recordReadingVisit(second)
            model.finishReading()
            try #require(model.errorMessage == nil)
            let disk = try LocalState.read(from: url)
            #expect(disk.visits?.map(\.key) == [second, first])
            #expect(disk.serif && disk.favorites.contains(first))
            await model.articleVisits.waitForIdle()
            #expect(try LocalState.read(from: url).visits == disk.visits)
        }
    }

    @Test func respectsSettingsLeaseAndReportsFailure() async throws {
        try await isolated { url in
            let writer = WorkspaceVisits()
            var state = LocalState()
            var errors = [Problem]()
            let lease = try SettingsWriteLease.acquire(home: url.deletingLastPathComponent())
            defer { withExtendedLifetime(lease) {} }
            writer.record(first, state: &state, url: url) { errors.append($0) }
            await writer.flushForReload()
            #expect(errors.count == 1)
            #expect(state.last == first)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }
}
