import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct LocationFixture {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let key = EntryKey(library: UUID(), document: UUID())
    let date = Date(timeIntervalSinceReferenceDate: 1000)
    init() throws { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false) }
    func clean() { try? FileManager.default.removeItem(at: home) }
    func entry(_ text: String, later: Bool = false) -> Entry {
        var doc = Document(id: key.document, title: "标题", body: text)
        doc.modified = later ? date.addingTimeInterval(10) : date
        let library = Library(id: key.library, name: "资料", revision: UUID(), root: home, documents: [doc])
        return Entry(library: library, mode: .readOnly, doc: doc)
    }
    func capture(_ text: String = "开头 原句 结尾", quote: String = "原句") throws -> (Clipping, ClippingLocation) {
        let source = entry(text)
        let page = ReadingPage(entry: source, sourceID: nil)
        let clip = try ClippingAnchor.capture(entry: source, page: page, selection: (page.text as NSString).range(of: quote))
        return (clip, try ClippingLocation(clip, in: source, page: page, method: .captured))
    }
}

@MainActor
struct LocationTests {
    @Test func independentArchiveKeepsNotesAndRejectsStaleUpdates() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, location) = try f.capture()
        let file = f.home.appending(path: ClippingPolicy.fileName)
        let store = ClippingStore(file: file)
        try store.save(clip)
        let before = try Data(contentsOf: file)
        let other = ClippingLocationStore(home: f.home)
        try store.locations.set(location, for: clip, expected: nil, live: store.items)
        #expect(try Data(contentsOf: file) == before)
        #expect(throws: Problem.self) { try other.set(location, for: clip, expected: nil, live: [clip]) }
        try store.updateNote("个人批注", replacing: clip)
        let reopened = ClippingStore(file: file)
        let current = try #require(reopened.items.first)
        #expect(reopened.locations.binding(current)?.current == location)
        #expect(location.before == "开头 ")
        #expect(location.after.hasPrefix(" 结尾"))
        #expect(location.target.note.isEmpty)
        try reopened.remove(current.id)
        #expect(ClippingLocationStore(home: f.home).binding(current) == nil)
    }

    @Test func deletionCannotLeaveContextFromAnotherWindow() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, location) = try f.capture()
        let primary = f.home.appending(path: ClippingPolicy.fileName)
        let sidecar = f.home.appending(path: LocationPolicy.file)
        let first = ClippingStore(file: primary)
        try first.save(clip)
        let stale = ClippingStore(file: primary)
        try first.relocate(clip, to: location, expected: nil)
        let original = try Data(contentsOf: primary)
        let context = try Data(contentsOf: sidecar)
        #expect(throws: Problem.self) { try stale.remove(clip.id) }
        #expect(try Data(contentsOf: primary) == original)
        #expect(try Data(contentsOf: sidecar) == context)
        try first.remove(clip.id, expected: clip)
        #expect(ClippingStore(file: primary).items.isEmpty)
        #expect(try Data(contentsOf: sidecar).range(of: Data(clip.quote.utf8)) == nil)
        #expect(throws: Problem.self) { try stale.relocate(clip, to: location, expected: nil) }
    }

    @Test func deletionFailsClosedOnCorruptContextOrChangedNote() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, _) = try f.capture()
        let primary = f.home.appending(path: ClippingPolicy.fileName)
        let sidecar = f.home.appending(path: LocationPolicy.file)
        let first = ClippingStore(file: primary)
        try first.save(clip)
        try first.updateNote("新批注", replacing: clip)
        #expect(throws: Problem.self) { try first.remove(clip.id, expected: clip) }
        let original = try Data(contentsOf: primary)
        let corrupt = Data("{}".utf8)
        try corrupt.write(to: sidecar)
        let reopened = ClippingStore(file: primary)
        #expect(throws: Problem.self) { try reopened.remove(clip.id) }
        #expect(try Data(contentsOf: primary) == original)
        #expect(try Data(contentsOf: sidecar) == corrupt)
    }

    @Test func duplicateAndOutOfRangeArchivesDisableOnlyLocations() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, location) = try f.capture()
        let store = ClippingLocationStore(home: f.home)
        try store.set(location, for: clip, expected: nil, live: [clip])
        let file = f.home.appending(path: LocationPolicy.file)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let rows = try #require(object["rows"] as? [[String: Any]])
        object["rows"] = rows + rows
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        #expect(ClippingLocationStore(home: f.home).issue != nil)
        var row = try #require(rows.first)
        var current = try #require(row["current"] as? [String: Any])
        var target = try #require(current["target"] as? [String: Any])
        target["offset"] = -1
        current["target"] = target
        row["current"] = current
        object["rows"] = [row]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        #expect(ClippingLocationStore(home: f.home).issue != nil)
        #expect(ClippingStore(file: f.home.appending(path: ClippingPolicy.fileName)).issue == nil)
    }

    @Test func corruptOrLinkedRecordsAreNeverOverwritten() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, location) = try f.capture()
        let file = f.home.appending(path: LocationPolicy.file)
        let bytes = Data("{}".utf8)
        try bytes.write(to: file)
        let store = ClippingLocationStore(home: f.home)
        #expect(store.issue != nil)
        #expect(throws: Problem.self) { try store.set(location, for: clip, expected: nil, live: [clip]) }
        #expect(try Data(contentsOf: file) == bytes)
        let other = f.home.appending(path: "other")
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        #expect(ClippingLocationStore(home: f.home).issue != nil)
        #expect(try Data(contentsOf: other) == bytes)
    }
}

struct HistoricalLocationTests {
    @Test func exactAndMovedAndRepeatedContext() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, context) = try f.capture()
        let same = try LocationReview.inspect(clip, entry: f.entry("开头 原句 结尾"), location: context)
        #expect(same.state == .exact)
        let moved = try LocationReview.inspect(clip, entry: f.entry("新段落\n\n开头 原句 结尾", later: true))
        #expect(moved.state == .moved)
        let changed = f.entry("过期 原句 样本\n\n开头 原句 结尾", later: true)
        let result = try LocationReview.inspect(clip, entry: changed, location: context)
        #expect(result.state == .ambiguous)
        #expect(result.candidates.count == 2)
        #expect(result.candidates[0].id > result.candidates[1].id)
    }

    @Test func revisedTextIsOnlyACandidate() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, context) = try f.capture("服务监听 8080 端口", quote: "8080")
        let next = f.entry("服务监听 9080 端口", later: true)
        let review = try LocationReview.inspect(clip, entry: next, location: context)
        #expect(review.state == .changed)
        #expect(review.candidates.first?.quote == "9080")
        #expect(clip.quote == "8080")
        #expect(throws: Problem.self) { try LocationReview.inspect(clip, entry: next, search: " ") }
        #expect(try LocationReview.inspect(clip, entry: next, search: "4040").state == .missing)
    }

    @Test func overlapUnicodeScopeAndCancellation() async throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let (clip, _) = try f.capture("aa", quote: "aa")
        let entry = f.entry("𠀀 e\u{301} aaa", later: true)
        #expect(try LocationReview.inspect(clip, entry: entry).candidates.count == 2)
        let big = f.entry(String(repeating: "a", count: LocationPolicy.candidates * 2), later: true)
        #expect(try LocationReview.inspect(clip, entry: big).state == .limited)
        let other = try LocationFixture()
        defer { other.clean() }
        #expect(try LocationReview.inspect(clip, entry: other.entry("aa")).state == .unavailable)
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try LocationReview.inspect(clip, entry: entry)
        }
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}

@MainActor
struct RebindingLocationTests {
    @Test func legacyPDFSelectionConfirmationReopenUndo() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let sample = try PDFOriginalFixture.request(at: f.home)
        var clip = sample.item
        clip.pdfAnchor = nil
        clip.note = "保留此批注"
        let file = f.home.appending(path: ClippingPolicy.fileName)
        let store = ClippingStore(file: file)
        try store.save(clip)
        let original = try Data(contentsOf: file)
        let request = LocationRequest(original: clip, prior: nil, entry: sample.entry,
                                      source: clip.sourceID, home: f.home)
        let report = try request.inspect(search: "")
        #expect(report.state == .ambiguous)
        let selection = try #require(report.candidates.last)
        let location = try request.prepare(selection)
        #expect(location.target.pdfAnchor == sample.item.pdfAnchor)
        _ = try PDFOriginalRequest(entry: sample.entry, item: location.target).selection().highlightedPage()
        try store.relocate(clip, to: location, expected: nil)
        #expect(throws: Problem.self) { try store.relocate(clip, to: location, expected: nil) }
        let restored = ClippingStore(file: file)
        #expect(restored.target(clip).pdfAnchor == sample.item.pdfAnchor)
        #expect(restored.items == [clip])
        try restored.relocate(clip, to: nil, expected: restored.locations.binding(clip))
        #expect(ClippingStore(file: file).target(clip) == clip)
        #expect(try Data(contentsOf: file) == original)
    }
}
