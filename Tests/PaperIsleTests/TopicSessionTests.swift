import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@MainActor
struct TopicSessionTests {
    private enum Fixture {
        static let count = TopicPolicy.minDocuments + 1
        static let single = "单行内容"
        static let prompt = "哪些条件相同"
        static let result = "核对范围"
        static let library = "临时资料"
        static let output = MarkdownExport.filename(result)
        static let done = "完成"
    }

    private func usingSession(_ test: (TopicSession) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        var book = try LibraryStore.create(at: root, name: Fixture.library)
        for number in TopicPolicy.first...Fixture.count {
            book = try LibraryStore.save(Document(title: "材料 \(number)", body: Fixture.single + String(number)), in: book)
        }
        let shelf = Shelf(library: book, mode: .readOnly)
        let selection = try TopicSelection(shelf: shelf, ids: Set(book.documents.map(\.id)))
        try await test(TopicSession(selection: selection) { [shelf] })
    }

    private func answer(_ preview: TopicPreview) throws -> TopicReport {
        let point: [String: Any] = ["text": Fixture.single, "citations": preview.excerpts.map(\.id)]
        let data = try JSONSerialization.data(withJSONObject: ["title": Fixture.result, "points": [point]])
        return try TopicReport(data: data, preview: preview)
    }

    @Test func changesInvalidateConsentAndOnlyExplicitGenerationUsesThePreview() async throws {
        try await usingSession { session in
            var calls = [String]()
            let generate: TopicSession.Generator = { preview in
                calls.append(preview.prompt)
                return try answer(preview)
            }
            session.generate(using: generate)
            #expect(session.operation == nil)
            await session.prepare()
            #expect(calls.isEmpty && session.preview != nil)
            session.setFocus(Fixture.prompt)
            session.generate(using: generate)
            #expect(session.preview == nil && session.operation == nil)
            await session.prepare()
            session.setIncludeNotes(true)
            #expect(session.preview == nil)
            session.select(UUID(), enabled: true)
            #expect(session.ids.count == Fixture.count)
            let documents = session.selection.documents
            let first = try #require(documents.first)
            session.select(first.id, enabled: false)
            await session.prepare()
            let input = try #require(session.preview)
            #expect(input.includeNotes && input.focus == Fixture.prompt)
            #expect(input.selection.documents == Array(documents.dropFirst()))
            session.generate(using: generate)
            session.generate(using: generate)
            session.setFocus("")
            session.select(first.id, enabled: true)
            #expect(session.activity == .generating && session.focus == Fixture.prompt && !session.ids.contains(first.id))
            await session.operation?.value
            #expect(calls == [input.prompt])
            let report = try #require(session.report)
            for (item, doc) in zip(report.citations, documents.dropFirst()) {
                #expect(try session.original(for: item) == doc.body)
            }
            session.adjust()
            #expect(session.preview?.prompt == input.prompt && session.report == nil)
            #expect(throws: Problem.self) { try session.original(for: report.citations[0]) }
        }
    }

    @Test func invalidEditsAndBadOutputsCanBeCorrectedWithoutASecondAutomaticRequest() async throws {
        try await usingSession { session in
            let ids = session.selection.documents.map(\.id)
            for id in ids.dropFirst() { session.select(id, enabled: false) }
            await session.prepare()
            #expect(session.issue != nil && session.preview == nil)
            for id in ids { session.select(id, enabled: true) }
            session.setFocus(String(repeating: Fixture.prompt, count: TopicPolicy.maxFocus))
            await session.prepare()
            #expect(session.issue != nil && session.preview == nil)
            session.setFocus(Fixture.prompt)
            await session.prepare()
            session.generate { try TopicReport(data: Data(), preview: $0) }
            await session.operation?.value
            #expect(session.issue != nil && session.report == nil && session.preview != nil)
            session.generate { try answer($0) }
            await session.operation?.value
            #expect(session.issue == nil && session.report != nil)
        }
    }

    @Test func cancelledLateReplyIsDiscardedAndRetryWorks() async throws {
        try await usingSession { session in
            await session.prepare()
            session.generate { preview in
                let result = try answer(preview)
                session.cancel()
                return result
            }
            await session.operation?.value
            #expect(session.report == nil && session.activity == nil && session.notice != nil)
            session.generate { try answer($0) }
            await session.operation?.value
            #expect(session.report != nil && session.notice == nil)
        }
    }

    @MainActor
    private final class MountedShelves {
        var shelves: [Shelf]

        init(_ shelf: Shelf) {
            shelves = [shelf]
        }
    }

    @Test func rejectsUnmountBeforeLaunchAndOnDiskEditDuringGeneration() async throws {
        try await usingSession { session in
            let mounted = MountedShelves(session.selection.shelf)
            let changing = TopicSession(selection: session.selection) { mounted.shelves }
            await changing.prepare()
            mounted.shelves.removeAll()
            changing.generate {
                Issue.record("Unmounted selection reached CLI")
                return try answer($0)
            }
            await changing.operation?.value
            #expect(changing.issue != nil && changing.report == nil)
            await session.prepare()
            session.generate { preview in
                let library = preview.selection.shelf.library
                _ = try LibraryStore.save(Document(title: Fixture.result, body: Fixture.single), in: library)
                return try answer(preview)
            }
            await session.operation?.value
            #expect(session.issue != nil && session.report == nil)
            session.generate {
                Issue.record("Stale selection reached CLI")
                return try answer($0)
            }
            await session.operation?.value
            #expect(session.issue != nil && session.report == nil)
        }
    }

    @Test func outputIsImmutableAndChecksDiskEvenAfterSuccessfulGeneration() async throws {
        try await usingSession { session in
            await session.prepare()
            session.generate { try answer($0) }
            await session.operation?.value
            let report = try #require(session.report)
            let source = session.selection.shelf.library
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: Fixture.output)
            session.output { checked in
                try MarkdownExport.report.write(checked.markdown, to: url, excluding: [source.root])
                return Fixture.done
            }
            session.output { _ in Issue.record("Duplicate output"); return nil }
            await session.operation?.value
            #expect(session.notice == Fixture.done)
            #expect(try Data(contentsOf: url) == Data(report.markdown.utf8))
            session.output { checked in
                try MarkdownExport.report.write(checked.markdown, to: url, excluding: [source.root])
                return Fixture.done
            }
            await session.operation?.value
            #expect(session.issue != nil && session.notice == nil)
            session.output { checked in
                let personal = try LibraryStore.create(at: folder.appending(path: UUID().uuidString), name: Fixture.library)
                let stored = try LibraryStore.save(checked.draft(), in: personal)
                let reopened = try LibraryStore.load(at: stored.root)
                #expect(reopened.documents.first?.body == report.body)
                return Fixture.done
            }
            await session.operation?.value
            #expect(session.notice == Fixture.done)
            #expect(try LibraryStore.load(at: source.root).revision == source.revision)
            _ = try LibraryStore.save(Document(title: Fixture.result, body: Fixture.single), in: source)
            session.output { _ in Issue.record("Stale result escaped"); return nil }
            await session.operation?.value
            #expect(session.notice == nil && session.issue != nil)
        }
    }
}
