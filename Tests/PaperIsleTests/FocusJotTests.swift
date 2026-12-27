import Foundation
import Testing
@testable import PaperIsle

struct FocusJotTests {
    private enum Sample {
        static let original = "  先核对资料\r\n\t保留末尾空格 "
        static let revised = "已核对，待整理"
        static let other = "另一份随手记"
        static let blank = " \t\n"
        static let invalid = "前段\u{0}后段"
        static let unit = "x"
        static let maximum = String(repeating: unit, count: FocusJotPolicy.maxLength)
        static let excessive = maximum + unit
        static let clusters = ["𠮷", "e\u{301}", "\r\n"]
        static let selected = " \t𠮷字 e\u{301}\r\n"
        static let prefix = "𠮷字开头"
        static let body = prefix + selected + "结尾"
    }

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let task = UUID()
        let review = UUID()
        var store: FocusJotStore { .init(home: home, taskID: task, reviewIdentity: review) }

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        }

        func remove() { try? FileManager.default.removeItem(at: home) }
    }

    @Test("重建存档对象后按任务和期次恢复，舍弃只影响当前随手记")
    func recoveryAndIsolation() throws {
        let f = try Fixture()
        defer { f.remove() }
        let next = FocusJotStore(home: f.home, taskID: f.task, reviewIdentity: UUID())
        let other = FocusJotStore(home: f.home, taskID: UUID(), reviewIdentity: f.review)
        #expect(try f.store.load() == nil)
        let saved = try f.store.save(Sample.original, replacing: nil)
        #expect(try next.load() == nil)
        #expect(try other.load() == nil)
        _ = try next.save(Sample.revised, replacing: nil)
        _ = try other.save(Sample.other, replacing: nil)
        let restored = try #require(try f.store.load())
        #expect(restored.text.utf8.elementsEqual(Sample.original.utf8))
        #expect(throws: (any Error).self) { try next.discard(saved) }
        #expect(throws: (any Error).self) { try other.save(Sample.revised, replacing: saved) }
        try f.store.discard(restored)
        #expect(try f.store.load() == nil)
        #expect(try next.load()?.text == Sample.revised)
        #expect(try other.load()?.text == Sample.other)
    }

    @Test("另一窗口改稿后，过期快照和未加载的窗口都不能覆盖或舍弃新稿")
    func staleWritesAndDiscards() throws {
        let f = try Fixture()
        defer { f.remove() }
        let first = f.store
        let second = f.store
        let old = try first.save(Sample.original, replacing: nil)
        let loaded = try #require(try second.load())
        let current = try second.save(Sample.revised, replacing: loaded)
        #expect(throws: (any Error).self) { try first.save(Sample.other, replacing: nil) }
        #expect(throws: (any Error).self) { try first.save(Sample.other, replacing: old) }
        #expect(throws: (any Error).self) { try first.discard(old) }
        #expect(try first.load()?.text == Sample.revised)
        try second.discard(current)
        #expect(throws: (any Error).self) { try first.save(Sample.other, replacing: current) }
        #expect(try first.load() == nil)
    }

    @Test("编辑允许清空和恰好达到上限，拒绝非法输入并保留原稿")
    func validationPreservesDraft() throws {
        let f = try Fixture()
        defer { f.remove() }
        try FocusJotPolicy.validate(String())
        try FocusJotPolicy.validate(Sample.maximum)
        let saved = try f.store.save(Sample.original, replacing: nil)
        for input in [Sample.invalid, Sample.excessive] {
            #expect(throws: (any Error).self) { try FocusJotPolicy.validate(input) }
            #expect(throws: (any Error).self) { try f.store.save(input, replacing: saved) }
            #expect(throws: (any Error).self) { try FocusJotSelection.extract(from: input, range: nil) }
        }
        #expect(try f.store.load()?.text == Sample.original)
    }

    @Test("全文和 UTF-16 选区按原始字节保留空白、换行与组合字符")
    func exactSelection() throws {
        let range = NSRange(location: Sample.prefix.utf16.count, length: Sample.selected.utf16.count)
        let whole = try FocusJotSelection.extract(from: Sample.body, range: nil)
        let part = try FocusJotSelection.extract(from: Sample.body, range: range)
        #expect(whole.utf8.elementsEqual(Sample.body.utf8))
        #expect(part.utf8.elementsEqual(Sample.selected.utf8))
    }

    @Test("空选区、空白段、越界、整数溢出和半个字符均不得回退为全文")
    func invalidSelection() {
        for input in [String(), Sample.blank] {
            #expect(throws: (any Error).self) { try FocusJotSelection.extract(from: input, range: nil) }
        }
        let body = Sample.blank + Sample.body
        let unit = Sample.unit.utf16.count
        let ranges: [NSRange] = [
            .init(location: .zero, length: .zero),
            .init(location: .zero, length: Sample.blank.utf16.count),
            .init(location: NSNotFound, length: unit),
            .init(location: -unit, length: unit),
            .init(location: unit, length: -unit),
            .init(location: unit, length: Int.max),
            .init(location: body.utf16.count, length: unit)
        ]
        for range in ranges {
            #expect(throws: (any Error).self) { try FocusJotSelection.extract(from: body, range: range) }
        }
        for cluster in Sample.clusters {
            let joined = Sample.unit + cluster + Sample.unit
            let split = unit + unit
            let before = NSRange(location: .zero, length: split)
            let after = NSRange(location: split, length: joined.utf16.count - split)
            for range in [before, after] {
                #expect(throws: (any Error).self) { try FocusJotSelection.extract(from: joined, range: range) }
            }
        }
    }
}
