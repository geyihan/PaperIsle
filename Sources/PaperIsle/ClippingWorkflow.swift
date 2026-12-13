import Foundation
import AppKit
import OSLog
import IsleCore

extension Clipping {
    var attribution: String {
        [libraryName, documentTitle, sourceName, locator].compactMap { $0 }.joined(separator: " · ")
    }

    func matches(_ query: String) -> Bool {
        guard query.count <= Policy.maxQuery else { return false }
        return query.isEmpty || quote.localizedCaseInsensitiveContains(query) ||
            note.localizedCaseInsensitiveContains(query) || attribution.localizedCaseInsensitiveContains(query)
    }
}

struct ClippingTarget: Equatable {
    let revision: ReadingRevision
    let sourceID: UUID?
    let range: NSRange

    init(checklist row: ChecklistRow) {
        revision = ReadingRevision(row.entry)
        sourceID = nil
        // A zero-length target opens the body without highlighting a guessed match.
        range = row.highlightRange() ?? NSRange(location: .zero, length: .zero)
    }

    init(_ clip: Clipping, in shelves: [Shelf]) throws {
        guard let shelf = shelves.first(where: { $0.id == clip.key.library }) else {
            throw Problem("原知识库没有连接。摘录仍保存在本机。")
        }
        guard let doc = shelf.library.documents.first(where: { $0.id == clip.key.document }) else {
            throw Problem("原文档已移除。可在“本机恢复副本”中检查原文档。")
        }
        let entry = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
        let page = ReadingPage(entry: entry, sourceID: clip.sourceID)
        guard let range = ClippingAnchor.locate(clip, entry: entry, page: page) else {
            throw Problem("原文已变化，无法唯一定位这段文字。摘录和批注已保留。")
        }
        self.range = range
        revision = ReadingRevision(entry)
        sourceID = clip.sourceID
    }
}

enum ClippingOutput {
    static let log = Logger(subsystem: Policy.subsystem, category: "clippings")

    static func draft(_ contents: String, items: [Clipping]) throws -> Document {
        let body = ClippingMarkdown.removingHeading(contents)
        guard let first = items.first, !body.clean.isEmpty,
              body.count <= Policy.maxNote, body.utf8.count <= Policy.maxRecord else {
            throw Problem("内容为空或超出 \(Policy.maxNote) 字的笔记限制，请减少选择或另存为 Markdown。")
        }
        let title = items.count == 1 ? "摘录 · " + first.documentTitle : "阅读摘录 · \(items.count) 则"
        return Document(title: String(title.prefix(Policy.maxName)).clean, body: body)
    }

    static func write(_ contents: String, to destination: URL, excluding protected: [URL]) throws {
        try MarkdownExport.clippings.write(contents, to: destination, excluding: protected)
        log.info("Exported selected clippings to Markdown")
    }

    @MainActor static func destination() -> URL? {
        MarkdownExport.destination(named: ClippingPolicy.exportName)
    }
}
