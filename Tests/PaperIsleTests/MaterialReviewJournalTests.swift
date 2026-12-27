import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MaterialReviewJournalTests {
    typealias Journal = MaterialReviewJournal
    typealias Rule = MaterialReviewPolicy

    @Test func independentBaselinesAndPrivateStorage() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let e = f.entry("敏感正文")
        let local = Entry(library: e.library, mode: .local, doc: e.doc)
        let link = MaterialReviewIndex.Link(owner: .project("private-id"), role: .project, key: f.key)
        let journal = try Journal(home: f.home)
        let file = f.home.appending(path: Rule.file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(throws: Problem.self) { try journal.prepare(.confirm(link, e, keepText: true)) }
        let data = try journal.prepare(.confirm(link, e, keepText: false))
        try journal.publish(data, home: f.home)
        for value in [e.doc.title, e.doc.body, e.library.root.path, "private-id", f.key.library.uuidString] {
            #expect(!String(decoding: data, as: UTF8.self).contains(value))
        }
        let restored = try Journal(home: f.home)
        let key = try Journal.key(link, e)
        let before = try #require(try restored.record(key, mode: e.mode))
        var budget = Rule.documentBytes
        #expect(try MaterialVersion(f.entry("已改正文"), remaining: &budget) != before.version)
        #expect(try Journal.key(link, local) != key)
        let moved = Library(id: f.key.library, name: "资料", revision: UUID(),
                            root: f.home.appending(path: "other"), documents: [e.doc])
        #expect(try Journal.key(link, Entry(library: moved, mode: e.mode, doc: e.doc)) != key)
        #expect(throws: Problem.self) { try journal.publish(journal.prepare(.clear), home: f.home) }
        try restored.publish(restored.prepare(.confirm(link, local, keepText: true)), home: f.home)
        let second = try Journal(home: f.home)
        let personal = try Journal.key(link, local)
        #expect(try second.record(personal, mode: .local)?.text == local.doc.body)
        #expect(throws: Problem.self) { try second.record(personal, mode: .editor) }
        try second.publish(second.prepare(.remove(personal)), home: f.home)
        #expect(try Journal(home: f.home).count == 1)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(local.doc.body))
    }

    @Test func rejectDamagedOrFutureRecordsAndLargeSnapshots() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let file = f.home.appending(path: Rule.file)
        for data in [Data("invalid".utf8), Data(#"{"schema":99,"records":[]}"#.utf8)] {
            try data.write(to: file)
            #expect(throws: Problem.self) { try Journal(home: f.home) }
            #expect(try Data(contentsOf: file) == data)
        }
        var budget = Rule.documentBytes
        #expect(throws: Problem.self) {
            try MaterialVersion(f.entry(String(repeating: "a", count: Rule.documentBytes + 1)), remaining: &budget)
        }
    }
}
