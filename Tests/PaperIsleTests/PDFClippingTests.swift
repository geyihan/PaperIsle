import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("本机 PDF 摘录与兼容存储")
struct PDFClippingTests {
    private let key = EntryKey(library: UUID(), document: UUID())
    private let sourceID = UUID()
    private let quote = "重复摘录"
    private let digest = LibraryFormat.sha(Data("临时 PDF".utf8))

    private func entry(title: String = "文档", replacement: String? = nil, moved: Bool = false) -> Entry {
        let pages = [Segment(locator: "第 1 页", text: quote),
                     Segment(locator: "第 4 页", text: moved ? "已移走" : "记录🌲" + quote)]
        let file = Source(id: sourceID, name: "资料.pdf", digest: replacement ?? digest, segments: pages)
        let doc = Document(id: key.document, title: title, body: "", sources: [file])
        let library = Library(id: key.library, name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        return Entry(library: library, mode: .readOnly, doc: doc)
    }

    private func capture(_ item: Entry, last: Bool = true) throws -> Clipping {
        let page = ReadingPage(entry: item, sourceID: sourceID)
        let range = (page.text as NSString).range(of: quote, options: last ? .backwards : [])
        return try ClippingAnchor.capture(entry: item, page: page, selection: range)
    }

    @Test func legacyReviewRequiresAllPagesEvenAtOriginalTimestamp() throws {
        let doc = entry()
        var clip = try capture(doc)
        clip.pdfAnchor = nil
        let result = try LocationReview.inspect(clip, entry: doc)
        #expect(result.state == .ambiguous)
        #expect(result.candidates.count == 2)
        let page = ReadingPage(entry: doc, sourceID: sourceID)
        #expect(ClippingAnchor.locate(clip, entry: doc, page: page) == nil)
        #expect(ClippingAnchor.locateAll([clip], entry: doc, page: page).isEmpty)
    }

    @Test func legacyArchiveReopensWithoutMigrationAndNewNotesSurviveRestart() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: ClippingPolicy.fileName)
        let current = entry()
        var legacy = try capture(current, last: false)
        legacy.pdfAnchor = nil
        let store = ClippingStore(file: file)
        try store.save(legacy)
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("pdfAnchor"))
        let reopened = ClippingStore(file: file)
        #expect(reopened.items == [legacy] && reopened.issue == nil)
        #expect(try Data(contentsOf: file) == bytes)
        var recent = try capture(current)
        let location = try #require(recent.pdfAnchor)
        try reopened.save(recent)
        recent.note = "页内批注"
        try reopened.save(recent)
        let saved = ClippingStore(file: file)
        #expect(saved.items.count == 2 && saved.items.contains(recent) && saved.items.contains(legacy))
        #expect(location.number == 4 && location.offset == "记录🌲".utf16.count)
        let link = TaskLink(id: UUID(), key: key, anchor: recent, title: "核对页面", created: Date())
        let restored = try JSONDecoder().decode(TaskLink.self, from: JSONEncoder().encode(link))
        try restored.validate()
        #expect(restored.anchor?.pdfAnchor == location)
    }

    @Test func differentPagesAreDistinctButRenameDoesNotDuplicateAnAnchor() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = ClippingStore(file: home.appending(path: ClippingPolicy.fileName))
        let original = entry()
        let first = try capture(original, last: false)
        let last = try capture(original)
        try store.save(first)
        try store.save(last)
        let renamed = entry(title: "改过名字的文档")
        let duplicate = try capture(renamed)
        #expect(duplicate.offset != last.offset)
        #expect(store.matching(duplicate) == last)
        let newSource = entry(replacement: LibraryFormat.sha(Data("替换".utf8)))
        let replacement = try capture(newSource)
        #expect(store.matching(replacement) == nil)
        #expect(throws: Problem.self) { try store.save(duplicate) }
        let page = ReadingPage(entry: renamed, sourceID: sourceID)
        let ranges = ClippingAnchor.locateAll([first, last], entry: renamed, page: page)
        let expected = [try capture(renamed, last: false).offset, duplicate.offset]
        #expect(ranges.map(\.location) == expected)
        #expect(store.items.count == 2)
    }

    @Test func changedSourceNeverFallsBackToRemainingOccurrence() throws {
        let original = try capture(entry())
        for variant in [entry(moved: true), entry(replacement: LibraryFormat.sha(Data()))] {
            let page = ReadingPage(entry: variant, sourceID: sourceID)
            #expect(ClippingAnchor.locate(original, entry: variant, page: page) == nil)
            #expect(throws: Problem.self) { try ClippingTarget(original, in: [Shelf(library: variant.library, mode: variant.mode)]) }
        }
    }

    @Test func corruptAnchorPreventsWritesAndKeepsLocalFile() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appending(path: ClippingPolicy.fileName)
        let store = ClippingStore(file: file)
        let original = try capture(entry())
        try store.save(original)
        var swapped = original
        swapped.pdfAnchor = nil
        #expect(throws: Problem.self) { try store.save(swapped) }
        let encoded = try String(contentsOf: file, encoding: .utf8)
        let broken = Data(encoded.replacingOccurrences(of: digest, with: "bad").utf8)
        try broken.write(to: file)
        let reopened = ClippingStore(file: file)
        #expect(reopened.items.isEmpty && reopened.issue != nil)
        #expect(throws: Problem.self) { try reopened.save(original) }
        #expect(try Data(contentsOf: file) == broken)
    }
}
