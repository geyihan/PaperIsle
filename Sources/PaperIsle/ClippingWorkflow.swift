import Foundation
import AppKit
import OSLog
import IsleStorage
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

    init(semantic entry: Entry, range: NSRange) {
        revision = ReadingRevision(entry)
        sourceID = nil
        self.range = range
    }

    init(question quote: EvidencePassage, in entry: Entry) {
        revision = ReadingRevision(entry)
        sourceID = quote.origin.sourceID
        range = quote.range
    }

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

enum ClippingDestination {
    static let unavailable = Problem("原文或编辑状态已变化，无法核对。请刷新后重试，摘录和批注已保留。")

    @MainActor static func current(_ item: Clipping, in model: Workspace) throws -> Entry {
        let target = model.clippings.target(item)
        guard case .clippings = model.panel, !model.inProgress, model.canSwitchEditor,
              model.markdownNotices[item.key.library] == nil, model.clippings.issue == nil,
              model.clippings.items.contains(item), let entry = model.materialEntry(target.key),
              CitationDocument(entry: entry).stable else { throw unavailable }
        if let tab = model.editor(for: target.key),
           tab.needsDecision || tab.pendingInput || tab.sourceChanged || tab.closing { throw unavailable }
        return entry
    }

    static func verified(_ item: Clipping, entry: Entry) throws -> ClippingTarget {
        try Task.checkCancellation()
        try item.validate()
        let origin = CitationDocument(entry: entry)
        guard origin.id == item.key, origin.stable, entry.library.root.isFileURL else { throw unavailable }
        let disk = try LibraryStore.loadSelection(at: entry.library.root, ids: [item.key.document])
        try Task.checkCancellation()
        guard let doc = disk.documents.first(where: { $0.id == item.key.document }),
              origin.matches(Entry(library: disk, mode: entry.mode, doc: doc)) else { throw unavailable }
        return try ClippingTarget(item, in: [Shelf(library: disk, mode: entry.mode)])
    }

    @MainActor static func reveal(_ item: Clipping, in model: Workspace) async throws {
        let entry = try current(item, in: model)
        let effective = model.clippings.target(item)
        let worker = Task.detached(priority: .userInitiated) { try verified(effective, entry: entry) }
        let target = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                            onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard model.clippings.target(item) == effective, try CitationDocument(entry: entry).matches(current(item, in: model)) else { throw unavailable }
        model.panel = nil
        model.navigate(effective.key)
        model.clippingTarget = target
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
