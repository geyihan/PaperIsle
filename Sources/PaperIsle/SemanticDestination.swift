import Foundation
import IsleCore
import IsleStorage

enum SemanticDestination {
    static let stale = Problem("文档、目录或原文已更改，请刷新知识库后重新检索。")
    static let ambiguous = Problem("无法在阅读版中唯一定位这段原文。请按文档标题打开并核对。")
    private static let edge = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#>*_-~[]()"))
    private static let maximumAnchors = 4

    /// Re-evaluate filters before disk access. Only the selected article and
    /// the recommendation seed, when present, are read from the saved library.
    static func resolve(_ hit: SemanticResults.Hit, selection: SemanticSelection,
                        intent: SemanticIntent) throws -> ClippingTarget {
        let corpus = try SemanticCorpus(selection: selection, intent: intent)
        guard corpus.candidates.contains(hit.source), hit.source.passages.contains(hit.excerpt)
        else { throw stale }
        if case .document(let seed) = corpus.seed { _ = try verify(seed, in: selection) }
        let entry = try verify(hit.source, in: selection)
        let range = try location(of: hit.excerpt, in: entry, intent: intent)
        try Task.checkCancellation()
        return ClippingTarget(semantic: entry, range: range)
    }

    private static func verify(_ source: SemanticSource, in selection: SemanticSelection) throws -> Entry {
        try Task.checkCancellation()
        let key = source.id
        guard let shelf = selection.shelves.first(where: { $0.id == key.library }),
              shelf.library.root == source.root, shelf.library.revision == source.revision,
              shelf.library.pendingIdentities[key.document] == nil,
              let entry = shelf.library.documents.first(where: { $0.id == key.document }) else { throw stale }
        let disk = try LibraryStore.loadSelection(at: shelf.library.root, ids: [key.document])
        try Task.checkCancellation()
        guard disk.id == key.library, disk.revision == source.revision, disk.pendingIdentities[key.document] == nil,
              let saved = disk.documents.first(where: { $0.id == key.document }),
              saved.modified == entry.modified, saved.folderID == entry.folderID,
              saved.title.utf8.elementsEqual(entry.title.utf8), saved.body.utf8.elementsEqual(entry.body.utf8)
        else { throw stale }
        return Entry(library: shelf.library, mode: shelf.mode, doc: entry)
    }

    /// Markdown offsets are not rendered offsets. Require the same visible
    /// anchor to be unique in both texts, excluding the title and attachments.
    static func location(of excerpt: SemanticPassage, in entry: Entry, intent: SemanticIntent) throws -> NSRange {
        let page = ReadingPage(entry: entry, sourceID: nil)
        switch excerpt.origin {
        case .title:
            guard entry.doc.title.utf8.elementsEqual(excerpt.text.utf8),
                  let title = page.runs.first(where: { $0.style == .title }) else { throw stale }
            return title.range
        case .body(let start):
            let body = entry.doc.body as NSString
            let length = excerpt.text.utf16.count
            guard start >= .zero, start <= body.length, length > .zero, length <= body.length - start,
                  body.substring(with: NSRange(location: start, length: length)).utf8.elementsEqual(excerpt.text.utf8)
            else { throw stale }
            var anchors = excerpt.text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: edge) }.filter { !$0.isEmpty }
                .sorted { $0.utf16.count > $1.utf16.count }
            if case .sentence(let query) = intent.source,
               let match = excerpt.text.range(of: query, options: SemanticPolicy.literalOptions) {
                anchors = [String(excerpt.text[match])]
            }
            let rawRange = NSRange(location: .zero, length: body.length)
            for text in anchors.prefix(maximumAnchors) {
                try Task.checkCancellation()
                guard let raw = unique(text, in: body, span: rawRange), raw.location >= start,
                      NSMaxRange(raw) <= start + length,
                      let visible = unique(text, in: page.text as NSString, span: page.bodyRange) else { continue }
                return visible
            }
            throw ambiguous
        }
    }

    private static func unique(_ text: String, in value: NSString, span: NSRange) -> NSRange? {
        guard !text.isEmpty else { return nil }
        let first = value.range(of: text, options: .literal, range: span)
        guard first.location != NSNotFound, first.length > .zero,
              first == value.range(of: text, options: [.literal, .backwards], range: span) else { return nil }
        return first
    }
}
