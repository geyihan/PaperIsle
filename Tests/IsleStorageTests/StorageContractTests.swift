import Foundation
import Testing
import IsleCore
@testable import IsleStorage

@Suite("存储读写契约")
struct StorageContractTests {
    @Test("并发提取相同与不同的原件，缓存只返回对应内容")
    func concurrentExtraction() async throws {
        let lines = ["第一份正文", "另一份正文", "不同的原件"]
        let repetitions = 16
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<repetitions {
                for line in lines {
                    group.addTask {
                        let data = Data(line.utf8)
                        let source = Source(name: "示例.txt", digest: LibraryFormat.sha(data), segments: [])
                        let result = try ExtractionCache.segments(data, item: LibraryFormat.Original(source))
                        #expect(result.map(\.text) == [line])
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("读接口只返回选区，写接口拒绝局部快照与过期版本")
    func snapshotContracts() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fs.removeItem(at: root) }
        let reader: any LibraryReading.Type = LibraryStore.self
        let writer: any DocumentWriting.Type = LibraryStore.self
        let book = try LibraryStore.create(at: root, name: "示例")
        let first = Document(title: "第一篇", body: "原文")
        let one = try LibraryStore.save(first, in: book)
        let both = try LibraryStore.save(Document(title: "第二篇", body: "另一篇"), in: one)
        #expect(throws: Problem.self) { try reader.loadSelection(at: root, ids: []) }
        let partial = try reader.loadSelection(at: root, ids: [first.id])
        #expect(partial.documents.map(\.id) == [first.id])
        var edit = first
        edit.body = "新内容"
        func write(_ snapshot: Library) throws -> Library {
            try writer.save(edit, in: snapshot, importing: [], removing: [], links: .automatic,
                            images: [], imagePolicy: .move)
        }
        #expect(throws: Problem.self) { try write(partial) }
        let committed = try write(both)
        #expect(throws: Problem.self) { try write(both) }
        let reopened = try reader.load(at: root)
        #expect(reopened.revision == committed.revision)
        #expect(reopened.documents.count == both.documents.count)
        #expect(reopened.documents.first { $0.id == first.id }?.body == edit.body)
    }
}
