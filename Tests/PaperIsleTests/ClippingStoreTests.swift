import Foundation
import Testing
import Darwin
import IsleCore
@testable import PaperIsle

@MainActor
struct ClippingStoreTests {
    private let key = EntryKey(library: UUID(), document: UUID())
    private let source = UUID()
    private let date = Date(timeIntervalSinceReferenceDate: 1_000)

    private func withFile(_ run: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try run(root.appending(path: ClippingPolicy.fileName))
    }

    private func item(id: UUID = UUID(), key: EntryKey? = nil, time: TimeInterval = 0,
                      quote: String = "摘录\n第二行", offset: Int = 5) -> Clipping {
        Clipping(id: id, key: key ?? self.key, sourceID: source, documentTitle: "原文",
                 libraryName: "只读选集", sourceName: "访谈.md", locator: "第 3 行",
                 quote: quote, note: "", offset: offset, created: date.addingTimeInterval(time), modified: date)
    }

    @Test func privateCopyRoundTripAndOrdering() throws {
        try withFile { file in
            let store = ClippingStore(file: file)
            #expect(store.items.isEmpty && store.issue == nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            var first = item()
            let duplicateDoc = EntryKey(library: UUID(), document: key.document)
            let second = item(key: duplicateDoc, time: 1)
            try store.save(second)
            try store.save(first)
            first.note = "## 我的判断\n\n~~~\n不影响原文\n~~~"
            try store.save(first)
            #expect(store.items == [second, first])
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let mode = try #require(attributes[.posixPermissions] as? NSNumber)
            #expect(mode.intValue == 0o600)
            let restored = ClippingStore(file: file)
            #expect(restored.items == store.items)
            try restored.remove(first.id)
            #expect(ClippingStore(file: file).items == [second])
            #expect(throws: Problem.self) { try restored.remove(first.id) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
                    == [ClippingPolicy.fileName])
        }
    }

    @Test func rejectInvalidOrDuplicateAndPreserveState() throws {
        try withFile { file in
            let store = ClippingStore(file: file)
            let original = item()
            try store.save(original)
            let before = try Data(contentsOf: file)
            var tooLong = original
            tooLong.note = String(repeating: "字", count: ClippingPolicy.maxNote + 1)
            for candidate in [item(), item(id: original.id, quote: "替换摘录"), item(offset: -1),
                              item(offset: ClippingPolicy.maxOffset + 1), item(quote: " \n"),
                              item(quote: "a\0b"), item(quote: String(repeating: "字", count: ClippingPolicy.maxQuote + 1)),
                              item(quote: "a" + String(repeating: "\u{301}", count: ClippingPolicy.maxQuote * 4)), tooLong] {
                #expect(throws: Problem.self) { try store.save(candidate) }
            }
            #expect(store.items == [original])
            #expect(try Data(contentsOf: file) == before)
            try store.save(item(offset: original.offset + 1))
            #expect(store.items.count == 2)
        }
    }

    @Test func staleWriterCannotUndoAnotherInstance() throws {
        try withFile { file in
            let first = ClippingStore(file: file)
            let staleEmpty = ClippingStore(file: file)
            let original = item()
            try first.save(original)
            #expect(throws: Problem.self) { try staleEmpty.save(item(offset: 6)) }
            let stale = ClippingStore(file: file)
            var edit = original
            edit.note = "已在另一个窗口保存"
            try first.save(edit)
            #expect(throws: Problem.self) { try stale.remove(original.id) }
            #expect(stale.items == [original])
            #expect(ClippingStore(file: file).items == [edit])
            #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
                    == [ClippingPolicy.fileName])
        }
    }

    @Test func corruptOrAmbiguousArchivesFailClosed() throws {
        try withFile { file in
            let original = item()
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original))
            let duplicate = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item()))
            let sameID = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item(id: original.id, offset: 7)))
            let invalid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item(offset: -1)))
            let archives: [[String: Any]] = [
                ["schema": 99, "items": [raw]], ["schema": 1, "items": [raw, duplicate]],
                ["schema": 1, "items": [raw, sameID]], ["schema": 1, "items": [invalid]]
            ]
            var samples = try archives.map { try JSONSerialization.data(withJSONObject: $0) }
            samples += [Data(), Data("[".utf8)]
            for data in samples {
                try data.write(to: file)
                let broken = ClippingStore(file: file)
                #expect(broken.issue != nil && broken.items.isEmpty)
                #expect(throws: Problem.self) { try broken.save(original) }
                #expect(try Data(contentsOf: file) == data)
            }
        }
    }

    @Test func refuseLinksAndDirectoryLock() throws {
        try withFile { file in
            let fs = FileManager.default
            let parent = file.deletingLastPathComponent()
            let store = ClippingStore(file: file)
            let original = item()
            try store.save(original)
            let before = try Data(contentsOf: file)
            let linked = parent.appending(path: "alias")
            try fs.linkItem(at: file, to: linked)
            #expect(ClippingStore(file: file).issue != nil)
            #expect(throws: Problem.self) { try store.remove(original.id) }
            try fs.removeItem(at: linked)
            try fs.createSymbolicLink(at: linked, withDestinationURL: file)
            #expect(ClippingStore(file: linked).issue != nil)
            let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            defer { flock(fd, LOCK_UN) }
            #expect(throws: Problem.self) { try store.remove(original.id) }
            #expect(try Data(contentsOf: file) == before)
        }
    }
}
