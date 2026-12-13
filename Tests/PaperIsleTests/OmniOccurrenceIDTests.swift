import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 重复任务历史标识")
struct OmniOccurrenceIDTests {
    private typealias Policy = TaskLinkPolicy
    private enum Sample {
        static let base = "task_7-A"
        static let first = base + ".0"
        static let later = base + ".123"
        static let name = "整理日志"
        static let suffix = ".1"
        static let longest = String(repeating: "x", count: Policy.maxID - suffix.utf8.count) + suffix
    }

    @Test func taskLinksKeepTheCompleteIdentifier() throws {
        for id in [Sample.base, Sample.first, Sample.later, Sample.longest] {
            #expect(Policy.validID(id))
            #expect(Policy.isOccurrenceID(id) == (id != Sample.base))
            let url = try Policy.remoteURL(id)
            #expect(url.absoluteString == Policy.remotePrefix + id)
            #expect(try Policy.taskID(url.absoluteString) == id)
        }
    }

    @Test func malformedOccurrencesAreNeverValidLinks() {
        for id in ["", ".", ".0", "a.", "a..1", "a.1.2", "a.b", "a.0b", "a.-1", "a.+1", "a.１",
                   "a.٢", "a.0\n", "a. 1", "a .0", "a.1/", "../a.0", "a/.1", "a.1?x", "a.1#x", "a%2E1",
                   "a.%31", "a.1\u{0301}", Sample.longest + "0"] {
            #expect(!Policy.validID(id))
            #expect(!Policy.isOccurrenceID(id))
            #expect(throws: Problem.self) { try Policy.taskID(Policy.remotePrefix + id) }
            #expect(throws: Problem.self) { try Policy.remoteURL(id) }
        }
    }

    @MainActor
    @Test func archiveKeepsCurrentAndPastLinksDistinct() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let key = EntryKey(library: UUID(), document: UUID())
        let store = TaskLinkStore(home: home)
        let statuses: [String: TaskLinkStatus] = [Sample.base: .open, Sample.first: .completed, Sample.later: .completed]
        for remote in statuses.keys {
            let id = UUID()
            try store.reserve(id: id, key: key, anchor: nil, title: Sample.name)
            try store.bind(id: id, remoteID: remote)
        }
        try store.refresh(key: key, statuses: statuses)
        let reloaded = TaskLinkStore(home: home)
        #expect(reloaded.issue == nil)
        #expect(reloaded.items.count == statuses.count)
        for (remote, expected) in statuses {
            let link = try #require(reloaded.items.first { $0.remoteID == remote })
            #expect(link.status == expected)
        }
    }
}
