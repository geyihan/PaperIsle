import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("核对后保存正文", .serialized)
struct VerifiedBodySaveTests {
    private enum Sample {
        static let timeout = DispatchTimeInterval.seconds(10)
        static let title = "示例纪要", attachment = "示例附件.txt", tag = "待核对"
        static let properties = ["状态": "已归档"]
        static let pending = "\r\n- [ ] 复核 Cafe\u{301}\r\n\t保留缩进\n"
        static let checked = "\r\n- [x] 复核 Cafe\u{301}\r\n\t保留缩进\n"
        static let appended = "\n补充记录", concurrent = "\n另一窗口的修改"
        static let notice = "等待刷新"
        static let invalidSuffixes = ["", " \t\n", "\u{0}", String(repeating: "字", count: Policy.maxNote + 1)]
    }

    private func draft(_ entry: Entry) throws -> DraftRecord {
        var input = EditorInput(library: entry.library, original: entry.doc, files: [], recovered: nil, asCopy: false)
        input.body += Sample.concurrent
        return try input.draft(id: UUID(), library: entry.library, original: entry.doc, existing: true)
    }

    private func expectUnchanged(_ entry: Entry, in model: Workspace) throws {
        let disk = try LibraryStore.load(at: entry.library.root)
        #expect(disk.revision == entry.library.revision)
        #expect(disk.documents == entry.library.documents)
        #expect(try DocumentHistory.list(entry.id, at: model.files.home).records.isEmpty)
        #expect(!model.inProgress)
    }

    private func reject(_ source: SOPSource, in model: Workspace,
                        verify: @escaping @Sendable () throws -> Void = {}) async {
        await #expect(throws: (any Error).self) {
            try await model.saveVerifiedBody(source.body + Sample.appended, source: source, verify: verify)
        }
    }

    @Test func singleTogglePreservesBytesMetadataHistoryAndReadingContext() async throws {
        try await CitationFixture.run(mounted: true) { model, _, other in
            let home = model.files.home, file = home.appending(path: Sample.attachment)
            let link = "[[\(other.doc.title)]]"
            let note = Document(title: Sample.title, body: link + Sample.pending + Sample.pending,
                                tags: [Sample.tag], attributes: Sample.properties)
            try Data(Sample.title.utf8).write(to: file)
            try await model.save(note, in: other.library, files: [file])
            let key = EntryKey(library: other.id.library, document: note.id)
            let before = try #require(model.materialEntry(key))
            try #require(!before.doc.sources.isEmpty && before.doc.references[other.doc.title] == other.doc.id)
            let source = try SOPSource(before)
            model.navigate(other.id, recordVisit: false)
            model.panel = .citationReview
            let panel = model.panel?.id
            let body = link + Sample.checked + Sample.pending
            let both = link + Sample.checked + Sample.checked
            let normalized = source.body.precomposedStringWithCanonicalMapping + Sample.appended
            for invalid in [both, normalized] {
                await #expect(throws: (any Error).self) {
                    try await model.saveVerifiedBody(invalid, source: source) {}
                }
            }
            try await model.saveVerifiedBody(body, source: source) {}
            let disk = try LibraryStore.load(at: before.library.root)
            let saved = try #require(disk.documents.first { $0.id == key.document })
            var expected = before.doc
            expected.body = body
            expected.modified = saved.modified
            #expect(saved == expected && saved.body.utf8.elementsEqual(body.utf8))
            #expect(disk.revision != source.revision && model.materialEntry(key)?.library.revision == disk.revision)
            #expect(model.materialEntry(key)?.doc == saved && model.materialEntry(other.id)?.doc == other.doc)
            #expect(model.current == other.id && model.panel?.id == panel && !model.inProgress)
            await reject(source, in: model)
            #expect(try LibraryStore.load(at: disk.root).revision == disk.revision)
            let records = try DocumentHistory.list(key, at: home).records
            let record = try #require(records.first)
            #expect(records == [record])
            let old = try DocumentHistory.preview(record, for: key, at: home)
            #expect(old.body.utf8.elementsEqual(source.body.utf8) && old.sources == before.doc.sources)
        }
    }

    @Test func invalidInputStaleOriginalAndCancelledRequestNeverWrite() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry)
            let invalid = Sample.invalidSuffixes.map { source.body + $0 } + ["", Sample.concurrent]
            for body in invalid {
                await #expect(throws: (any Error).self) { try await model.saveVerifiedBody(body, source: source) {} }
            }
            var changed = entry.doc
            changed.body += Sample.concurrent
            let forged = Entry(library: entry.library, mode: entry.mode, doc: changed)
            await reject(try SOPSource(forged), in: model)
            let job = Task { @MainActor in
                try await model.saveVerifiedBody(source.body + Sample.appended, source: source) {}
            }
            job.cancel()
            await #expect(throws: CancellationError.self) { try await job.value }
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func cancellationInsideDetachedPreflightRetiresTentativeHistory() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry)
            let ready = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: .zero)
            let job = Task { @MainActor in
                defer { ready.continuation.finish() }
                try await model.saveVerifiedBody(source.body + Sample.appended, source: source) {
                    ready.continuation.yield()
                    guard gate.wait(timeout: .now() + Sample.timeout) == .success else {
                        throw WritingPolicy.stale
                    }
                }
            }
            defer { job.cancel(); gate.signal() }
            var events = ready.stream.makeAsyncIterator()
            let entered: Void? = await events.next()
            try #require(entered != nil)
            job.cancel()
            gate.signal()
            await #expect(throws: CancellationError.self) { try await job.value }
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func readOnlyMountCannotUseEarlierWriteAccess() async throws {
        try await CitationFixture.run(mounted: true) { model, entry, _ in
            let source = try SOPSource(entry)
            try model.toggleWrite(source.mount)
            let current = try #require(model.materialEntry(entry.id))
            try #require(current.mode == .readOnly)
            await reject(source, in: model)
            await reject(try SOPSource(current), in: model)
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func editorDraftQueueAndPendingRefreshBlockWrites() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry)
            try #require(model.editors.draftWrites.reserve())
            await reject(source, in: model)
            model.editors.draftWrites.release()
            model.markdownNotice(Sample.notice, id: entry.id.library)
            await reject(source, in: model)
            model.markdownNotice(nil, id: entry.id.library)
            let tab = EditorSession(library: entry.library, document: entry.doc, files: [])
            model.tabState.open(tab)
            await reject(source, in: model)
            tab.input.body += Sample.concurrent
            await reject(source, in: model)
            #expect(tab.input.body == source.body + Sample.concurrent)
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func diskOnlyAndInMemoryDraftAreBothProtected() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry), pending = try draft(entry)
            let home = model.files.home
            _ = try DraftStore.load(home: home).saving(pending)
            await reject(source, in: model)
            let stored = try DraftStore.load(home: home)
            try #require(stored.items == [pending] && model.drafts?.items.isEmpty == true)
            model.editors.drafts = stored
            _ = try stored.removing(pending.id)
            await reject(source, in: model)
            #expect(model.drafts?.items == [pending])
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func permissionRevokedDuringVerificationCannotPublish() async throws {
        try await CitationFixture.run(mounted: true) { model, entry, _ in
            let source = try SOPSource(entry), url = model.files.settings
            await reject(source, in: model) {
                var state = try LocalState.read(from: url)
                state.mounts.removeAll { $0.id == source.key.library }
                state.baselines = nil
                try state.save(to: url)
            }
            #expect(try LocalState.read(from: url).mounts.isEmpty)
            #expect(model.materialEntry(entry.id)?.mode == .editor)
            try expectUnchanged(entry, in: model)
        }
    }

    @Test func rejectedVerificationAndConcurrentDiskEditDoNotCreateHistory() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry)
            await reject(source, in: model) { throw WritingPolicy.stale }
            try expectUnchanged(entry, in: model)
            await reject(source, in: model) {
                var edited = entry.doc
                edited.body += Sample.concurrent
                _ = try LibraryStore.save(edited, in: entry.library)
            }
            let disk = try LibraryStore.load(at: entry.library.root)
            let other = try #require(disk.documents.first { $0.id == entry.doc.id })
            #expect(other.body == source.body + Sample.concurrent && disk.revision != source.revision)
            #expect(try DocumentHistory.list(entry.id, at: model.files.home).records.isEmpty)
        }
    }

    @Test func competingAppendsFromOneRevisionHaveOneWinner() async throws {
        try await CitationFixture.run { model, entry, _ in
            let source = try SOPSource(entry)
            let first = Task { @MainActor in
                try? await model.saveVerifiedBody(source.body + Sample.appended, source: source) {}
            }
            let second = Task { @MainActor in
                try? await model.saveVerifiedBody(source.body + Sample.concurrent, source: source) {}
            }
            let a: Void? = await first.value, b: Void? = await second.value
            try #require((a == nil) != (b == nil))
            let expected = source.body + (a == nil ? Sample.concurrent : Sample.appended)
            let disk = try LibraryStore.load(at: entry.library.root)
            #expect(disk.documents.first { $0.id == entry.doc.id }?.body == expected)
            #expect(model.materialEntry(entry.id)?.doc.body == expected)
            let records = try DocumentHistory.list(entry.id, at: model.files.home).records
            let record = try #require(records.first)
            #expect(records == [record])
        }
    }
}
