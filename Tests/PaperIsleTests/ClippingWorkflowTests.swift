import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct ClippingWorkflowTests {
    private func material() throws -> (Shelf, Clipping) {
        let source = Source(name: "核对手册.md", digest: "demo", segments: [
            Segment(locator: "第 5 行", text: "摘录这一行"),
            Segment(locator: "第 7 行", text: "这一行未选中")
        ])
        let doc = Document(title: "部门交接", body: "", sources: [source])
        let library = Library(id: UUID(), name: "共享资料", revision: UUID(),
                              root: Desktop.home.appending(path: "只读选集"), documents: [doc])
        let entry = Entry(library: library, mode: .readOnly, doc: doc)
        let page = ReadingPage(entry: entry, sourceID: source.id)
        let range = (page.text as NSString).range(of: source.segments[0].text)
        var item = try ClippingAnchor.capture(entry: entry, page: page, selection: range)
        item.note = "仅供自己使用"
        return (Shelf(library: library, mode: .readOnly), item)
    }

    @Test func readonlyClippingBacklinksAndSearch() throws {
        let (shelf, item) = try material()
        let target = try ClippingTarget(item, in: [shelf])
        #expect(target.sourceID == item.sourceID && target.range.location == item.offset)
        #expect(item.matches("第 5 行") && item.matches("自己") && item.matches("选集"))
        #expect(!item.matches("未选中"))
        #expect(throws: Problem.self) { try ClippingTarget(item, in: []) }
        let empty = Library(id: shelf.id, name: "变更", revision: UUID(), root: shelf.library.root, documents: [])
        #expect(throws: Problem.self) { try ClippingTarget(item, in: [Shelf(library: empty, mode: .readOnly)]) }
    }

    @Test func draftHasLocalBacklinkAndNoRawFile() throws {
        let (shelf, item) = try material()
        let text = try ClippingMarkdown.render([item], includeNotes: false)
        let draft = try ClippingOutput.draft(text, items: [item])
        #expect(draft.sources.isEmpty)
        #expect(!draft.body.hasPrefix("# ") && !draft.body.contains(item.note))
        #expect(!draft.body.contains("这一行未选中"))
        let entry = Entry(library: shelf.library, mode: .local, doc: draft)
        let page = ReadingPage(entry: entry, sourceID: nil)
        #expect(page.runs.compactMap(\.link).contains(.document(item.key)))
        #expect(page.runs.contains { $0.style == .quote })
        #expect(!page.text.contains(item.key.link))
        for url in ["https://example.com", item.key.link + "?action=x", "file:///tmp", "example"] {
            #expect(ClippingMarkdown.reference(in: "资料 · [在纸屿中打开](\(url))") == nil)
        }
        #expect(throws: Problem.self) {
            try ClippingOutput.draft(String(repeating: "文", count: Policy.maxNote + 1), items: [item])
        }
    }

    @Test func diskExportDoesNotOverwriteOrEnterLibraries() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let locked = root.appending(path: "资料", directoryHint: .isDirectory)
        try fs.createDirectory(at: locked, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: root) }
        let file = root.appending(path: ClippingPolicy.exportName)
        let (_, item) = try material()
        let text = try ClippingMarkdown.render([item], includeNotes: false)
        try ClippingOutput.write(text, to: file, excluding: [locked])
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        #expect(throws: Problem.self) { try ClippingOutput.write("替换", to: file, excluding: [locked]) }
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        let alias = root.appending(path: "外观", directoryHint: .isDirectory)
        try fs.createSymbolicLink(at: alias, withDestinationURL: locked)
        for destination in [locked.appending(path: "内容.md"), alias.appending(path: "内容.md"), root.appending(path: "批注.pdf")] {
            #expect(throws: Problem.self) { try ClippingOutput.write(text, to: destination, excluding: [locked]) }
        }
        #expect(try fs.contentsOfDirectory(atPath: locked.path).isEmpty)
    }
}
