import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
struct WeekFollowUpStoreTests {
    private enum Sample {
        static let monday = "2026-12-28", title = "交付联调", revised = "交付联调第二轮"
        static let reason = "等待验收窗口", summary = "已完成预检"
        static let remote = "of_follow_up", library = "测试资料", markdown = "## 验收\n- [ ] 核查交付"
        static let report = WeekReportOptions(includeNotes: true, includeDetails: true)
    }

    private func isolated(_ run: (PlanStore, Date, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try run(PlanStore(home: home), WeekPolicy.decode(Sample.monday), home)
    }

    private func row(_ id: UUID, in week: WeekSnapshot, store: PlanStore) throws -> WeekFollowUp.Row {
        let page = try WeekFollowUp(week: week, items: store.items)
        return try #require(page.rows.first { $0.id == id })
    }

    private func assertBlocked(_ row: WeekFollowUp.Row, store: PlanStore, version: UUID,
                               draft: WeekScheduleDraft = .init()) {
        #expect(throws: Problem.self) { try store.followUpItem(row, draft: draft, version: version) }
        #expect(throws: Problem.self) { try store.toggleFollowUp(row, draft: draft, version: version) }
    }

    @Test func completingAndReopeningRenamedCarryoverPreservesBothArchiveAndReport() throws {
        try isolated { store, start, home in
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let task = PlanItem(title: Sample.title, planned: start)
            try store.save(task, replacing: nil)
            try store.saveWeek(start: start, notes: WeekNotes(summary: Sample.summary), version: store.generation)
            let week = try #require(store.weeks.first)
            @MainActor func report() throws -> String {
                try store.weekReport(start: start, version: store.generation).make(options: Sample.report).markdown
            }
            let original = try report()
            try store.reschedule(start: start, changes: [task.id: next], reason: Sample.reason, version: store.generation)
            let moved = try #require(store.items.first)
            var renamed = moved
            renamed.title = Sample.revised
            try store.save(renamed, replacing: moved)
            let open = try row(task.id, in: week, store: store)
            #expect(open.entry.title == Sample.title && open.current == renamed)
            #expect(try store.followUpItem(open, draft: .init(), version: store.generation) == renamed)
            try store.toggleFollowUp(open, draft: .init(), version: store.generation)
            let done = try row(task.id, in: week, store: store)
            #expect(done.current?.status == .done && done.current?.completed != nil)
            #expect(done.current?.planned == next && done.current?.moves == moved.moves)
            #expect(try report() == original)
            assertBlocked(open, store: store, version: store.generation)
            try store.toggleFollowUp(done, draft: .init(), version: store.generation)
            let reopened = PlanStore(home: home)
            #expect(reopened.items == [renamed] && reopened.weeks == [week])
            #expect(try report() == original)
        }
    }

    @Test func liveMarkdownFollowUpDoesNotCheckOffTheSourceOrCreateAnArchive() throws {
        try isolated { store, start, home in
            let folder = home.appending(path: Sample.library, directoryHint: .isDirectory)
            let doc = Document(title: Sample.title, body: Sample.markdown)
            let library = try LibraryStore.save(doc, in: LibraryStore.create(at: folder, name: Sample.library))
            let entry = Entry(library: library, mode: .local, doc: try #require(library.documents.first))
            let tasks = try ChecklistParser.tasks(in: entry.doc.body)
            var task = try PlanWorkflow.checklist(ChecklistRow(entry: entry, item: #require(tasks.first)))
            task.planned = start
            try store.save(task, replacing: nil)
            let week = try WeekSnapshot.capture(items: store.items, start: start, at: start)
            let before = try Data(contentsOf: folder.appending(path: Policy.manifest))
            try store.toggleFollowUp(row(task.id, in: week, store: store), draft: .init(), version: store.generation)
            let reopened = PlanStore(home: home)
            let updated = try #require(reopened.items.first)
            #expect(updated.status == .done && updated.markdown == task.markdown && updated.key == entry.id)
            #expect(reopened.weeks.isEmpty)
            #expect(try Data(contentsOf: folder.appending(path: Policy.manifest)) == before)
            #expect(try LibraryStore.load(at: folder).documents.first?.body == Sample.markdown)
        }
    }

    @Test func removedAndMissingRowsNeverMatchByTitleAndExternalStatusIsReadOnly() throws {
        try isolated { store, start, home in
            let local = PlanItem(title: Sample.title, planned: start)
            let external = OmniPlanRecord(id: Sample.remote, title: Sample.title, project: nil, tags: [],
                                          planned: start, due: nil, completed: nil, status: .open)
            try store.save(local, replacing: nil)
            try store.merge([external], links: [])
            try store.saveWeek(start: start, notes: .init(), version: store.generation)
            let week = try #require(store.weeks.first)
            let remote = try #require(store.items.first { $0.origin == .omniFocus })
            let linked = try row(remote.id, in: week, store: store)
            #expect(try store.followUpItem(linked, draft: .init(), version: store.generation) == remote)
            #expect(throws: Problem.self) {
                try store.toggleFollowUp(linked, draft: .init(), version: store.generation)
            }
            try store.remove(try #require(store.items.first { $0.id == local.id }))
            try store.save(PlanItem(title: Sample.title, planned: start), replacing: nil)
            try store.merge([], links: [])
            let file = home.appending(path: PlanArchivePolicy.file)
            let before = try Data(contentsOf: file), version = store.generation
            for id in [local.id, remote.id] {
                let unavailable = try row(id, in: week, store: store)
                #expect(unavailable.current == nil && !unavailable.canToggle)
                assertBlocked(unavailable, store: store, version: version)
            }
            #expect(try Data(contentsOf: file) == before)
            #expect(store.generation == version && store.weeks == [week])
        }
    }

    @Test func onlyConflictingDraftRowsAreBlockedAndCancelledStatusRequiresEditor() throws {
        try isolated { store, start, _ in
            let next = try #require(WeekPolicy.shift(start, by: WeekPolicy.next))
            let task = PlanItem(title: Sample.title, planned: start)
            let other = PlanItem(title: Sample.revised, planned: start)
            let cancelled = PlanItem(title: Sample.title, status: .cancelled, planned: start)
            for item in [task, other, cancelled] { try store.save(item, replacing: nil) }
            let week = try WeekSnapshot.capture(items: store.items, start: start, at: start)
            let target = try row(task.id, in: week, store: store)
            let version = store.generation
            assertBlocked(target, store: store, version: version, draft: .init(selected: [task.id]))
            assertBlocked(target, store: store, version: version, draft: .init(changes: [task.id: next]))
            let closed = try row(cancelled.id, in: week, store: store)
            #expect(try store.followUpItem(closed, draft: .init(), version: version).status == .cancelled)
            #expect(throws: Problem.self) { try store.toggleFollowUp(closed, draft: .init(), version: version) }
            #expect(store.generation == version)
            let unrelated = WeekScheduleDraft(changes: [other.id: next], reason: Sample.reason)
            try store.toggleFollowUp(target, draft: unrelated, version: version)
            #expect(store.items.first { $0.id == task.id }?.status == .done)
            #expect(store.items.first { $0.id == other.id }?.planned == start)
        }
    }

    @Test func undoRestoresInProgressAndExactCompletionDateOnlyOnce() throws {
        try isolated { store, start, home in
            let tasks = [PlanItem(title: Sample.title, status: .doing, planned: start),
                         PlanItem(title: Sample.revised, status: .done, planned: start, completed: start)]
            for item in tasks { try store.save(item, replacing: nil) }
            try store.saveWeek(start: start, notes: .init(), version: store.generation)
            let week = try #require(store.weeks.first), original = store.items
            let file = home.appending(path: PlanArchivePolicy.file)
            for task in tasks {
                let target = try row(task.id, in: week, store: store)
                let undo = try store.toggleFollowUp(target, draft: .init(), version: store.generation)
                let changed = try #require(store.items.first { $0.id == task.id })
                #expect(changed.status == (task.status == .done ? PlanStatus.todo : .done))
                #expect((changed.completed == nil) == (task.status == .done))
                let before = try Data(contentsOf: file)
                #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init(selected: [task.id])) }
                #expect(try Data(contentsOf: file) == before)
                try store.undoFollowUp(undo, draft: .init())
                let restored = try Data(contentsOf: file)
                #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init()) }
                #expect(try Data(contentsOf: file) == restored)
                let reopened = PlanStore(home: home)
                #expect(reopened.items == original && reopened.weeks == [week])
            }
        }
    }

    @Test func evenAnUnrelatedWriteInvalidatesPriorUndo() throws {
        try isolated { store, start, home in
            let task = PlanItem(title: Sample.title, planned: start)
            try store.save(task, replacing: nil)
            let week = try WeekSnapshot.capture(items: store.items, start: start, at: start)
            let target = try row(task.id, in: week, store: store)
            let undo = try store.toggleFollowUp(target, draft: .init(), version: store.generation)
            try store.save(PlanItem(title: Sample.revised), replacing: nil)
            let current = store.items, version = store.generation
            #expect(throws: Problem.self) { try store.undoFollowUp(undo, draft: .init()) }
            #expect(store.generation == version && store.items == current)
            #expect(PlanStore(home: home).items == current)
        }
    }

    @Test func rejectsStaleGenerationExternalChangesAndCorruptArchiveWithoutWriting() throws {
        try isolated { store, start, home in
            let task = PlanItem(title: Sample.title, planned: start)
            try store.save(task, replacing: nil)
            let week = try WeekSnapshot.capture(items: store.items, start: start, at: start)
            let target = try row(task.id, in: week, store: store)
            let stale = store.generation
            try store.saveWeek(start: start, notes: .init(), version: stale)
            assertBlocked(target, store: store, version: stale)
            let version = store.generation, prior = store.items
            let other = PlanStore(home: home)
            try other.save(PlanItem(title: Sample.revised, planned: start), replacing: nil)
            let file = home.appending(path: PlanArchivePolicy.file)
            let concurrent = try Data(contentsOf: file)
            assertBlocked(target, store: store, version: version)
            #expect(try Data(contentsOf: file) == concurrent)
            let broken = Data(concurrent.prefix(1))
            try broken.write(to: file, options: .atomic)
            assertBlocked(target, store: store, version: version)
            store.reload()
            #expect(store.issue != nil && store.generation == version && store.items == prior)
            assertBlocked(target, store: store, version: version)
            #expect(try Data(contentsOf: file) == broken)
        }
    }
}
