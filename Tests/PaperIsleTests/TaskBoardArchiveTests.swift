import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardArchiveTests {
    @Test func rejectBrokenColumnsAndDuplicates() throws {
        for mutation in ["order","name","closed","blank","oversize","limit","tag","duplicate","identity","future"] {
            var state = TaskBoardState()
            switch mutation {
            case "order": state.columns[1] = state.columns[0]
            case "name": state.columns[0].title = state.columns[1].title
            case "closed": state.columns[0].title = TaskBoardPolicy.finished
            case "blank": state.columns[0].title = " "
            case "oversize": state.columns[0].title = String(repeating:"甲", count:TaskBoardPolicy.maxName + 1)
            case "limit": state.columns[0].limit = Int.max
            case "tag": state.columns[0].tag = "tag.123"
            case "duplicate": state.columns[0].tag = "one"; state.columns[1].tag = "one"
            case "identity":
                let key = UUID()
                state.columns[0].positions = [key]
                state.columns[1].positions = [key]
            default: state.schema = Int.max
            }
            #expect(throws: Problem.self) { try state.validate() }
        }
    }

    @Test @MainActor func separateAndCompareBeforeReplacing() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home)
        let item = PlanItem(title:"不得保存任务标题", note:"不得保存私有备注")
        try store.save(item, replacing:nil)
        let version = store.generation
        let archive = TaskBoardArchive(home:home)
        let a = try archive.read(), b = try archive.read()
        let path = home.appending(path: TaskBoardPolicy.file)
        #expect(!FileManager.default.fileExists(atPath:path.path))
        var next = a.state
        next.columns[1].limit = 3
        next.columns[1].positions = [UUID(),item.reviewIdentity]
        next.columns.swapAt(1,2)
        let saved = try archive.save(next, replacing:a, store:store, version:version)
        #expect(try archive.read().state == saved.state)
        #expect(saved.state.columns[2].positions == [item.id])
        #expect(store.generation == version)
        #expect(PlanStore(home:home).items == [item])
        let raw = try String(contentsOf:path,encoding:.utf8)
        #expect(!raw.contains(item.title) && !raw.contains(item.note))
        #expect(throws: Problem.self) { try archive.save(next,replacing:b,store:store,version:version) }
        try store.save(PlanItem(title:"其他"),replacing:nil)
        #expect(throws: Problem.self) { try archive.save(saved.state,replacing:saved,store:store,version:version) }
        #expect(try String(contentsOf:path,encoding:.utf8) == raw)
    }

    @Test func unsafeFilesRemainUntouched() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let archive = TaskBoardArchive(home:home)
        let path = home.appending(path:TaskBoardPolicy.file)
        for bytes in [Data(),Data("{".utf8),Data(repeating:0,count:TaskBoardPolicy.maxBytes+1)] {
            try bytes.write(to:path)
            #expect(throws: Problem.self) { try archive.read() }
            #expect(try Data(contentsOf:path) == bytes)
        }
        let other = home.appending(path:"other")
        try FileManager.default.moveItem(at:path,to:other)
        try FileManager.default.createSymbolicLink(at:path,withDestinationURL:other)
        #expect(throws: Problem.self) { try archive.read() }
    }
}
