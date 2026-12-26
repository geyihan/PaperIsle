import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("报告版本事务")
struct ReportArchiveTests {
    private func isolated(_ work: (ReportArchive, UUID, ReportEntry) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let date = PlanPolicy.calendar.startOfDay(for: .now)
        let context = ReportContext(kind: .day, date: date, filter: .init())
        let entry = ReportEntry(context: context, source: .init(plan: ReportSourceStamp.digest(nil)),
                                content: .daily(.init(date: date, summary: "保留输入")))
        try work(ReportArchive(home: home), UUID(), entry)
    }

    @Test func recheckRefusesChangedAndRemovedSources() throws {
        try isolated { archive, id, initial in
            let prior = try archive.save(initial, id: id, expected: nil, checkpoint: false)
            let plan = ReportSourceStamp.digest(Data([1]))
            let copy = try archive.recheck(id: id, expected: prior.revision, plan: plan)
            #expect(copy.id != id && copy.current.manual == initial.manual && copy.current.source.plan == plan)
            var edited = initial
            edited.id = UUID()
            edited.content = .daily(.init(date: initial.context.date, summary: "另一份总结"))
            let updated = try archive.save(edited, id: id, expected: prior.revision, checkpoint: true)
            #expect(throws: (any Error).self) { try archive.recheck(id: id, expected: prior.revision, plan: plan) }
            try archive.remove(id: id, expected: updated.revision)
            #expect(throws: (any Error).self) { try archive.recheck(id: id, expected: updated.revision, plan: plan) }
            #expect(try archive.list().entries.map(\.id) == [copy.id])
        }
    }

    @MainActor @Test func sessionRestartConflictAndFork() throws {
        try isolated { archive, _, initial in
            let first = ReportSession(home: archive.home)
            first.stage(initial)
            #expect(first.flush(pin: true))
            let opened = try #require(first.book)
            let second = ReportSession(home: archive.home, book: try archive.read(opened.id))
            var edited = initial
            edited.id = UUID()
            edited.composition = "新稿"
            first.stage(edited)
            #expect(ReportSession.flushAll())
            #expect(first.book?.history.count == 1)
            edited.id = UUID()
            edited.composition = "另一窗口"
            second.stage(edited)
            #expect(!second.flush())
            #expect(second.canExportText)
            #expect(second.pending?.composition == edited.composition)
            second.fork()
            #expect(second.pending == nil)
            #expect(try archive.list().entries.count == 2)
            #expect(try archive.read(opened.id).current.composition == "新稿")
            second.reset()
            #expect(second.book == nil)
        }
    }

    @MainActor @Test func automaticSave() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = ReportSession(home: home)
        let day = PlanPolicy.calendar.startOfDay(for: .now)
        for summary in ["第一稿", "最终稿"] {
            session.stage(.init(context: .init(kind: .day, date: day, filter: .init()),
                                source: .init(plan: ReportSourceStamp.digest(nil)),
                                content: .daily(.init(date: day, summary: summary))))
        }
        for _ in 0..<12 where session.pending != nil { try await Task.sleep(for: ReportPolicy.delay / 2) }
        let saved = try #require(session.book)
        #expect(try ReportArchive(home: home).read(saved.id).current.manual == "最终稿")
        #expect(saved.history.isEmpty)
    }

    @MainActor @Test func compareRestoreAndUndo() throws {
        try isolated { archive, _, initial in
            let session = ReportSession(home: archive.home)
            var original = initial
            original.snapshot = "任务甲 12月1日 45分"
            session.stage(original)
            #expect(session.flush(pin: true))
            var changed = original
            changed.id = UUID()
            changed.snapshot = "任务乙 12月2日 60分"
            session.stage(changed)
            #expect(session.flush())
            let difference = original.compared(to: changed)
            #expect(difference.lines.map(\.kind) == [.removed, .added])
            let restored = try session.restore(original.id)
            #expect(restored.id != original.id)
            #expect(restored.snapshot == original.snapshot)
            let undo = try session.restore(changed.id)
            #expect(undo.snapshot == changed.snapshot)
            let current = try #require(session.book)
            #expect(try archive.read(current.id).history.count == 3)
            #expect(throws: Problem.self) { try session.restore(UUID()) }
            changed.snapshot = String(repeating: "核对\n", count: 800)
            #expect(original.compared(to: changed).grouped)
        }
    }

    @MainActor @Test func delayedSnapshotPreservesPinnedDraft() throws {
        try isolated { archive, _, initial in
            let session = ReportSession(home: archive.home)
            session.stage(initial)
            #expect(session.flush(pin: true))
            session.completeSnapshot("第一版预览")
            #expect(session.flush())
            #expect(session.book?.history.isEmpty == true)
            var next = initial
            next.id = UUID()
            next.snapshot = "第二版预览"
            session.stage(next)
            session.completeSnapshot("迟到的预览")
            #expect(session.flush())
            #expect(session.book?.history.first?.snapshot == "第一版预览")
            #expect(session.book?.current.snapshot == next.snapshot)
        }
    }

    @Test func transaction() throws {
        try isolated { store, id, initial in
            let first = try store.save(initial, id: id, expected: nil, checkpoint: false)
            var next = initial
            next.id = UUID()
            next.composition = "改写一"
            let second = try store.save(next, id: id, expected: first.revision, checkpoint: true)
            #expect(try ReportArchive(home: store.home).read(id).history.first?.manual == initial.manual)
            #expect(try store.list().entries.first?.versions == 1)
            #expect(throws: Problem.self) { try store.save(initial, id: id, expected: first.revision, checkpoint: false) }
            #expect(throws: Problem.self) { try store.remove(id: id, expected: first.revision) }
            #expect(try store.read(id).current.composition == next.composition)
            #expect(!FileManager.default.fileExists(atPath: store.home.appendingPathComponent(PlanArchivePolicy.file).path))
            try store.remove(id: id, expected: second.revision)
            #expect(try store.list().entries.isEmpty)
            #expect(throws: Problem.self) { try store.save(next, id: id, expected: second.revision, checkpoint: false) }
        }
    }

    @MainActor @Test func unchangedTokenDoesNotAuthorizeExternalEdits() throws {
        try isolated { archive, id, initial in
            let original = try archive.save(initial, id: id, expected: nil, checkpoint: false)
            let listing = try #require(archive.list().entries.first)
            let session = ReportSession(home: archive.home, book: original)
            let file = archive.home.appendingPathComponent(id.uuidString + ReportPolicy.file)
            var external = original
            external.current.composition = "其他编辑器已修改"
            let changed = try JSONEncoder().encode(external)
            try changed.write(to: file)
            let current = try archive.read(id)
            #expect(current.revision.id == listing.revision.id)
            #expect(current.revision.digest != listing.revision.digest)
            session.stage(initial)
            #expect(!session.flush())
            #expect(session.pending != nil)
            #expect(throws: Problem.self) { try archive.remove(id: id, expected: listing.revision) }
            #expect(try Data(contentsOf: file) == changed)
            session.reset()
        }
    }

    @Test func invalidAndCorrupted() throws {
        try isolated { store, id, entry in
            let first = try store.save(entry, id: id, expected: nil, checkpoint: false)
            let file = store.home.appendingPathComponent(id.uuidString + ReportPolicy.file)
            let before = try Data(contentsOf: file)
            var invalid = entry
            invalid.id = UUID()
            invalid.composition = String(repeating: "字", count: AppleWritingPolicy.maxInput + 1)
            #expect(throws: Problem.self) { try store.save(invalid, id: id, expected: first.revision, checkpoint: true) }
            #expect(try Data(contentsOf: file) == before)
            let broken = Data(before.prefix(before.count / 2))
            try broken.write(to: file)
            #expect(throws: (any Error).self) { try store.save(entry, id: id, expected: first.revision, checkpoint: false) }
            #expect(try Data(contentsOf: file) == broken)
            #expect(try store.list().unreadable == 1)
            try FileManager.default.removeItem(at: file)
            let link = store.home.appendingPathComponent("protected")
            try before.write(to: link)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: link)
            #expect(throws: Problem.self) { try store.read(id) }
            #expect(try Data(contentsOf: link) == before)
        }
    }

    @Test func interruptedAndUnknownSchema() throws {
        try isolated { store, id, entry in
            let book = try store.save(entry, id: id, expected: nil, checkpoint: false)
            let file = store.home.appendingPathComponent(id.uuidString + ReportPolicy.file)
            let staged = store.home.appendingPathComponent("." + UUID().uuidString)
            try Data([1]).write(to: staged)
            #expect(try store.list().entries.map(\.id) == [id])
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            json["schema"] = ReportPolicy.schema + 1
            let unknown = try JSONSerialization.data(withJSONObject: json)
            try unknown.write(to: file)
            #expect(throws: ReportPolicy.self) { try store.remove(id: id, expected: book.revision) }
            #expect(try Data(contentsOf: file) == unknown)
        }
    }

    @Test func fullArchiveRejectsForkButSupportsExistingDraftAndRemoval() throws {
        try isolated { store, id, initial in
            let first = try store.save(initial, id: id, expected: nil, checkpoint: false)
            var last = first
            for _ in 1..<ReportPolicy.maxReports {
                last = try store.save(initial, id: UUID(), expected: nil, checkpoint: false)
            }
            let listing = try store.list()
            #expect(listing.entries.count == ReportPolicy.maxReports && listing.unreadable == 0)
            #expect(try store.list().entries.count == ReportPolicy.maxReports)
            var edited = initial
            edited.id = UUID()
            let preset = try #require(ReportLayout.presets.first)
            edited.layout = preset
            #expect(throws: Problem.self) { try store.save(edited, id: id, expected: first.revision, checkpoint: true) }
            #expect(try store.read(id).revision == first.revision)
            var legacy = initial
            legacy.id = UUID()
            let revised = try store.save(legacy, id: id, expected: first.revision, checkpoint: true)
            #expect(revised.history.count == 1)
            try store.remove(id: last.id, expected: last.revision)
            let fork = try store.save(edited, id: id, expected: revised.revision, checkpoint: true)
            #expect(fork.id != id && fork.history.count == 2)
            #expect(try store.read(id).revision == revised.revision)
        }
    }

    @Test func retention() throws {
        try isolated { _, id, entry in
            var journal = try ReportJournal(id: id, current: entry)
            for _ in 0...ReportPolicy.maxHistory {
                var next = entry
                next.id = UUID()
                try journal.replace(next, checkpoint: true)
            }
            #expect(journal.history.count == ReportPolicy.maxHistory)
            #expect(!journal.history.contains { $0.id == entry.id })
            let saved = journal.revision
            let invalid = ReportEntry(context: .init(kind: .day, date: entry.context.date,
                                                     filter: .init(query: "different")),
                                      source: entry.source, content: entry.content)
            #expect(throws: ReportPolicy.self) { try journal.replace(invalid, checkpoint: false) }
            #expect(journal.revision == saved)
        }
    }
}
