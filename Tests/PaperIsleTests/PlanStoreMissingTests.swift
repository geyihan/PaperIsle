import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("按预览清理失联副本与撤销")
struct PlanStoreMissingTests {
    private enum Sample {
        static let first = "first", middle = "middle", last = "last", active = "active"
        static let linked = "linked", saved = "saved", noted = "noted"
        static let title = "同名任务", memo = "本机保留", monday = "2026-12-14"
        static let folder = OmniCatalog.Folder(id: "folder", name: "书会", parentID: nil)
        static let project = OmniCatalog.Project(id: "project", name: "校对", folderID: folder.id)
        static let path = PlanFacet(id: project.id, path: [folder.name, project.name])
        static let tag = PlanFacet(id: "tag", path: ["验收"])
        static let all = [first, active, linked, saved, middle, noted, last]

        static func snapshot(_ ids: [String], day: Date) -> OmniSnapshot {
            let records = ids.map { id in
                OmniPlanRecord(id: id, title: title, project: path, tags: [tag], planned: id == saved ? day : nil,
                               due: day, completed: id == last ? day : nil, status: id == last ? .completed : .open)
            }
            let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: ids, parents: [:])
            return OmniSnapshot(items: records, catalog: catalog)
        }
    }
    private typealias S = Sample
    private typealias Preview = OmniMissingCleanup.Preview
    private let key = EntryKey(library: UUID(), document: UUID())

    private func link(_ remote: String, in links: TaskLinkStore) throws {
        let id = UUID()
        try links.reserve(id: id, key: key, anchor: nil, title: S.title)
        try links.bind(id: id, remoteID: remote)
    }

    private func isolated(_ run: @MainActor (PlanStore, URL, Preview) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: home) }
        let store = PlanStore(home: home), day = try WeekPolicy.decode(S.monday)
        try store.save(PlanItem(title: S.title), replacing: nil)
        try link(S.linked, in: store.taskLinks)
        try store.mergeSnapshot(S.snapshot(S.all, day: day), links: store.taskLinks.items, at: day)
        let original = try #require(store.items.first { $0.remoteID == S.noted })
        var edit = original
        edit.note = S.memo
        try store.save(edit, replacing: original)
        try store.saveWeek(start: day, notes: .init(summary: S.memo), version: store.generation)
        try store.setProjectDocument(key, projectID: S.project.id, linked: true, version: store.generation)
        try store.saveCustomer(name: S.folder.name, scope: .init(folderID: S.folder.id), version: store.generation)
        try store.mergeSnapshot(S.snapshot([S.active], day: day), links: store.taskLinks.items, at: day)
        await store.syncActivity.waitForComparison()
        let review = try OmniMissingCleanup.Review(items: store.items, weeks: store.weeks, links: store.taskLinks.items,
                                                    version: store.generation)
        let selection = Set(store.items.filter { $0.remoteID == S.first || $0.remoteID == S.last }.map(\.id))
        let preview = try review.preview(selection: selection)
        try await run(store, home, preview)
    }

    @Test("只移除选中的同名副本，重开和单次撤销均保留归档、关联与顺序")
    func restore() async throws {
        try await isolated { store, home, preview in
            let before = store.items, weeks = store.weeks, prefs = store.preferences
            let documents = store.projectDocuments, catalog = store.catalog, stamp = store.lastSync
            let latest = try #require(store.syncActivity.state.latest)
            let changes = try #require(store.syncActivity.state.lastChanges)
            let linkFile = home.appending(path: TaskLinkArchivePolicy.file)
            let links = try Data(contentsOf: linkFile)
            @MainActor func check(_ current: PlanStore, expected: [PlanItem]) throws {
                #expect(current.issue == nil && current.items == expected)
                #expect(current.weeks == weeks && current.preferences == prefs)
                #expect(current.projectDocuments == documents && current.catalog == catalog && current.lastSync == stamp)
                #expect(try Data(contentsOf: linkFile) == links)
                #expect(store.syncActivity.state.latest?.id == latest.id)
                #expect(store.syncActivity.state.lastChanges?.id == changes.id)
            }
            let token = try store.cleanMissing(preview)
            #expect(token.count == 2 && token.version == store.generation && token.version != preview.version)
            let retained = before.filter { $0.remoteID != S.first && $0.remoteID != S.last }
            try check(store, expected: retained)
            let reopened = PlanStore(home: home)
            try check(reopened, expected: retained)
            #expect(throws: Problem.self) { try reopened.undoMissing(token) }
            #expect(throws: Problem.self) { try store.cleanMissing(preview) }
            try store.undoMissing(token)
            #expect(token.version != store.generation)
            #expect(throws: Problem.self) { try store.undoMissing(token) }
            try check(store, expected: before)
            try check(PlanStore(home: home), expected: before)
        }
    }

    @Test("空选、乱序、重复、篡改及混入受保护任务均整体拒绝")
    func exactSelection() async throws {
        try await isolated { store, home, preview in
            let file = home.appending(path: PlanArchivePolicy.file)
            let before = store.items, bytes = try Data(contentsOf: file)
            let first = try #require(preview.items.first)
            var altered = first
            altered.title = S.memo
            var unknown = first
            unknown.id = UUID()
            var samples = [[], [first, first], [altered], [unknown], Array(preview.items.reversed())]
            for item in before where !item.missing || item.key != nil || item.remoteID == S.noted || item.remoteID == S.saved {
                samples.append([first, item])
            }
            for rows in samples {
                let forged = Preview(version: preview.version, items: rows)
                #expect(throws: Problem.self) { try store.cleanMissing(forged) }
            }
            #expect(store.generation == preview.version && store.items == before)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test("跨进程写入、未核对的操作和目录锁同时保护清理与撤销", arguments: [false, true])
    func conflicts(_ undo: Bool) async throws {
        try await isolated { store, home, preview in
            let token = undo ? try store.cleanMissing(preview) : nil
            let file = home.appending(path: PlanArchivePolicy.file), before = store.items, version = store.generation
            @MainActor func attempt() throws {
                if let token { try store.undoMissing(token) }
                else { _ = try store.cleanMissing(preview) }
            }
            let checkpoint = OmniWriteCheckpoint(home: home)
            let bytes = try Data(contentsOf: file)
            _ = try withExtendedLifetime(checkpoint.acquire()) {
                #expect(throws: Problem.self) { try attempt() }
            }
            let pending = try checkpoint.acquire().reserve()
            #expect(throws: Problem.self) { try attempt() }
            #expect(try checkpoint.pending() == pending)
            try checkpoint.acquire().clear(pending)
            _ = try LocalArchiveFile<PlanArchivePolicy>(home: home).exclusively {
                #expect(throws: Problem.self) { try attempt() }
            }
            #expect(try Data(contentsOf: file) == bytes)
            let writer = PlanStore(home: home)
            try writer.save(PlanItem(title: S.memo), replacing: nil)
            let modified = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try attempt() }
            #expect(try Data(contentsOf: file) == modified)
            #expect(store.generation == version && store.items == before)
        }
    }

    @Test("任务关联变化后即使计划版本未变，也不允许清理或撤销", arguments: [false, true])
    func changedLinks(_ undo: Bool) async throws {
        try await isolated { store, home, preview in
            let token = undo ? try store.cleanMissing(preview) : nil
            let file = home.appending(path: PlanArchivePolicy.file), before = store.items, version = store.generation
            let bytes = try Data(contentsOf: file)
            try link(S.first, in: TaskLinkStore(home: home))
            @MainActor func attempt() throws {
                if let token { try store.undoMissing(token) }
                else { _ = try store.cleanMissing(preview) }
            }
            #expect(throws: Problem.self) { try attempt() }
            store.taskLinks.reload()
            #expect(throws: Problem.self) { try attempt() }
            #expect(try Data(contentsOf: file) == bytes)
            #expect(store.generation == version && store.items == before)
        }
    }

    @Test("再次同步同一来源时按新任务读取，未清理的任务保留原身份，旧撤销失效")
    func returns() async throws {
        try await isolated { store, home, preview in
            let before = store.items
            let token = try store.cleanMissing(preview)
            let day = try WeekPolicy.decode(S.monday)
            try store.mergeSnapshot(S.snapshot(S.all, day: day), links: store.taskLinks.items, at: day)
            #expect(throws: Problem.self) { try store.undoMissing(token) }
            for original in before {
                let current = try #require(store.items.first { $0.remoteID == original.remoteID })
                #expect(!current.missing)
                #expect((current.id != original.id) == preview.items.contains(original))
            }
            #expect(PlanStore(home: home).items == store.items)
        }
    }
}
