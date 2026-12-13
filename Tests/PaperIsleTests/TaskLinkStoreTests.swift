import Darwin
import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct TaskLinkStoreTests {
    private typealias Settings = TaskLinkArchivePolicy
    private let key = EntryKey(library: UUID(), document: UUID())
    private let title = "核对原文"
    private let remote = "of-test_ID"

    private func isolated(_ run: (URL, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try run(home, home.appending(path: Settings.file))
    }

    private func anchor(offset: Int = .zero) -> Clipping {
        .init(id: UUID(), key: key, sourceID: UUID(), documentTitle: "计划", libraryName: "参考资料",
              sourceName: "报告.pdf", locator: "第 2 页", quote: "第一行\n第二行", note: "",
              offset: offset, created: Date(), modified: Date())
    }

    @Test func reservationSurvivesRestartAndBindingOnlyUpdatesLocalArchive() throws {
        try isolated { home, file in
            let fs = FileManager.default
            let first = TaskLinkStore(home: home)
            #expect(first.issue == nil && first.items.isEmpty)
            #expect(!fs.fileExists(atPath: file.path))
            let id = UUID(), clip = anchor()
            try first.reserve(id: id, key: key, anchor: clip, title: title)
            let restored = TaskLinkStore(home: home)
            let pending = try #require(restored.items.first)
            #expect(pending.id == id && pending.key == key && pending.anchor == clip)
            #expect(pending.status == nil && pending.remoteID == nil && pending.checked == nil)
            #expect(throws: Problem.self) {
                try restored.reserve(id: UUID(), key: key, anchor: nil, title: title)
            }
            try restored.bind(id: id, remoteID: remote)
            let bound = try #require(TaskLinkStore(home: home).items.first)
            #expect(bound.remoteID == remote && bound.status == .open && bound.checked != nil)
            #expect(bound.anchor == clip && bound.created == pending.created)
            #expect(throws: Problem.self) { try restored.bind(id: id, remoteID: "another") }
            let second = UUID()
            try restored.reserve(id: second, key: key, anchor: nil, title: title)
            #expect(throws: Problem.self) { try restored.bind(id: second, remoteID: remote) }
            try restored.remove(id: id)
            #expect(TaskLinkStore(home: home).items.map(\.id) == [second])
            #expect(throws: Problem.self) { try restored.remove(id: id) }
            let mode = try fs.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            #expect(mode?.intValue == Desktop.privateFileMode)
            #expect(try fs.contentsOfDirectory(atPath: home.path) == [Settings.file])
        }
    }

    @Test func refreshRequiresExactDocumentAndCompleteBoundSet() throws {
        try isolated { home, file in
            let store = TaskLinkStore(home: home)
            let other = EntryKey(library: UUID(), document: key.document)
            let a = UUID(), b = UUID(), outside = UUID(), pending = UUID()
            for (id, scope, value) in [(a, key, "a"), (b, key, "b"), (outside, other, "c")] {
                try store.reserve(id: id, key: scope, anchor: nil, title: title)
                try store.bind(id: id, remoteID: value)
            }
            try store.reserve(id: pending, key: key, anchor: nil, title: title)
            let snapshot = store.items
            let before = try Data(contentsOf: file)
            let invalid: [[String: TaskLinkStatus]] = [
                [:], ["a": .completed], ["a": .completed, "c": .open],
                ["a": .completed, "b": .open, "c": .missing], ["a": .completed, "/": .dropped]
            ]
            for response in invalid {
                #expect(throws: Problem.self) { try store.refresh(key: key, statuses: response) }
            }
            #expect(store.items == snapshot)
            #expect(try Data(contentsOf: file) == before)
            try store.refresh(key: key, statuses: ["a": .completed, "b": .dropped])
            #expect(store.items.first { $0.id == a }?.status == .completed)
            #expect(store.items.first { $0.id == b }?.status == .dropped)
            try store.refresh(key: key, statuses: ["a": .missing, "b": .open])
            #expect(store.items.first { $0.id == a }?.status == .missing)
            #expect(store.items.first { $0.id == a }?.remoteID == "a")
            for id in [outside, pending] {
                #expect(store.items.first { $0.id == id } == snapshot.first { $0.id == id })
            }
            #expect(TaskLinkStore(home: home).items == store.items)
        }
    }

    @Test func rejectsMismatchedAnchorsMalformedInputsAndExcessRecords() throws {
        try isolated { home, file in
            let store = TaskLinkStore(home: home)
            let other = EntryKey(library: key.library, document: UUID())
            let id = UUID()
            for text in ["", " ", "未完成 ", "多\n行", String(repeating: "字", count: TaskLinkPolicy.maxTitle + 1)] {
                #expect(throws: Problem.self) { try store.reserve(id: id, key: key, anchor: nil, title: text) }
            }
            #expect(throws: Problem.self) { try store.reserve(id: id, key: other, anchor: anchor(), title: title) }
            #expect(throws: Problem.self) { try store.reserve(id: id, key: key, anchor: anchor(offset: -1), title: title) }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            try store.reserve(id: id, key: key, anchor: nil, title: title)
            #expect(throws: Problem.self) { try store.reserve(id: id, key: other, anchor: nil, title: title) }
            for value in ["", "/", "a?b", "a\n", String(repeating: "x", count: TaskLinkPolicy.maxID + 1)] {
                #expect(throws: Problem.self) { try store.bind(id: id, remoteID: value) }
            }
            for i in 1..<TaskLinkPolicy.maxPerDocument {
                try store.reserve(id: UUID(), key: key, anchor: nil, title: title + String(i))
            }
            #expect(throws: Problem.self) { try store.reserve(id: UUID(), key: key, anchor: nil, title: "额外任务") }
            try store.reserve(id: UUID(), key: other, anchor: nil, title: title)
            #expect(TaskLinkStore(home: home).items.count == TaskLinkPolicy.maxPerDocument + 1)
        }
    }

    @Test func staleOrLockedWriterKeepsPendingReceiptForRecovery() throws {
        try isolated { home, file in
            let first = TaskLinkStore(home: home)
            let staleEmpty = TaskLinkStore(home: home)
            let id = UUID()
            try first.reserve(id: id, key: key, anchor: nil, title: title)
            #expect(throws: Problem.self) { try staleEmpty.reserve(id: UUID(), key: key, anchor: nil, title: title) }
            let stale = TaskLinkStore(home: home)
            try first.reserve(id: UUID(), key: key, anchor: nil, title: "另一项任务")
            let bytes = try Data(contentsOf: file)
            #expect(throws: Problem.self) { try stale.bind(id: id, remoteID: remote) }
            #expect(stale.items.first?.remoteID == nil)
            #expect(try Data(contentsOf: file) == bytes)
            stale.reload()
            #expect(stale.items == first.items)
            let fd = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: Problem.self) { try stale.remove(id: id) }
            #expect(try Data(contentsOf: file) == bytes)
            try #require(flock(fd, LOCK_UN) == 0)
            try stale.bind(id: id, remoteID: remote, status: .completed)
            #expect(TaskLinkStore(home: home).items == stale.items)
            #expect(stale.items.first { $0.id == id }?.status == .completed)
        }
    }

    @Test func rejectsCorruptInconsistentAndUnsupportedArchivesUntilReloaded() throws {
        try isolated { home, file in
            let store = TaskLinkStore(home: home)
            let id = UUID()
            try store.reserve(id: id, key: key, anchor: anchor(), title: title)
            let good = try Data(contentsOf: file)
            let pending = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(store.items[0])) as? [String: Any])
            func row(_ additions: [String: Any]) -> [String: Any] {
                pending.merging(additions) { _, replacement in replacement }
            }
            let second = row(["id": UUID().uuidString])
            let bound: [String: Any] = ["remoteID": remote, "status": TaskLinkStatus.open.rawValue,
                                         "checked": Date().timeIntervalSinceReferenceDate]
            let invalid = [
                [pending, pending], [pending, second], [row(["status": "open"])], [row(["remoteID": remote])],
                [row(["checked": 0])], [row(["title": ""])], [row(["created": 1e16])],
                [row(bound), second.merging(bound) { _, new in new }],
                [row(bound.merging(["status": "unsupported"]) { _, new in new })]
            ]
            var samples = try invalid.map { try JSONSerialization.data(withJSONObject: ["schema": Settings.schema, "items": $0]) }
            samples.append(try JSONSerialization.data(withJSONObject: ["schema": Settings.schema + 1, "items": []]))
            samples += [Data(), Data("[".utf8)]
            for data in samples {
                try data.write(to: file)
                store.reload()
                #expect(store.issue != nil && store.items.isEmpty)
                #expect(throws: Problem.self) { try store.reserve(id: id, key: key, anchor: nil, title: title) }
                #expect(try Data(contentsOf: file) == data)
            }
            try good.write(to: file)
            store.reload()
            #expect(store.issue == nil && store.items.first?.id == id)
        }
    }

    @Test func refusesLinkedArchiveWithoutTouchingTarget() throws {
        try isolated { home, file in
            let fs = FileManager.default
            let store = TaskLinkStore(home: home)
            let id = UUID()
            try store.reserve(id: id, key: key, anchor: nil, title: title)
            let bytes = try Data(contentsOf: file)
            let target = home.appending(path: "alias")
            try fs.linkItem(at: file, to: target)
            #expect(TaskLinkStore(home: home).issue != nil)
            #expect(throws: Problem.self) { try store.remove(id: id) }
            try fs.removeItem(at: file)
            try fs.createSymbolicLink(at: file, withDestinationURL: target)
            #expect(TaskLinkStore(home: home).issue != nil)
            #expect(throws: Problem.self) { try store.remove(id: id) }
            #expect(try Data(contentsOf: target) == bytes)
        }
    }
}
