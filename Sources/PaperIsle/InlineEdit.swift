import Foundation
import IsleCore

/// Accept only one task toggle or one status change. Construct the write from
/// the mounted snapshot, never from the document or library supplied by a view.
enum InlineEdit {
    static let busy = Problem("有编辑或保存操作尚未完成。")
    static let stale = Problem("文档或访问权限已变化，请关闭此窗口并刷新知识库。")
    static let conflict = Problem("这篇文档有未保存的草稿，请先在草稿箱处理。")
    static let invalid = Problem("每次只能修改一条任务的勾选状态或一篇文档的状态属性。")

    static func save(_ proposed: Document, replacing entry: Entry, in shelf: Shelf,
                     drafts: DraftStore, home: URL = Desktop.home) throws -> Library {
        try Task.checkCancellation()
        let original = try mountedDocument(for: entry, in: shelf)
        let change = try validated(proposed, original: original)
        try requireNoDraft(for: entry.id, drafts: drafts, home: home)
        return try DocumentHistory.save(change, in: shelf.library, links: .preserve, at: home)
    }

    static func mountedDocument(for entry: Entry, in shelf: Shelf) throws -> Document {
        guard shelf.mode.writable, entry.mode == shelf.mode, entry.library.id == shelf.id,
              entry.library.root == shelf.library.root, entry.library.revision == shelf.library.revision,
              let original = shelf.library.documents.first(where: { $0.id == entry.doc.id }),
              original == entry.doc, original.body.utf8.elementsEqual(entry.doc.body.utf8)
        else { throw stale }
        return original
    }

    static func requireNoDraft(for key: EntryKey, drafts: DraftStore, home: URL) throws {
        try checkDrafts(drafts, for: key)
        // Another app instance may have saved a draft since the last refresh.
        try checkDrafts(DraftStore.load(home: home), for: key)
    }

    private static func checkDrafts(_ store: DraftStore, for key: EntryKey) throws {
        guard !store.items.contains(where: {
            $0.existing && $0.libraryID == key.library && $0.documentID == key.document
        }) else { throw conflict }
    }

    static func validated(_ proposed: Document, original: Document) throws -> Document {
        guard proposed.id == original.id, proposed.body.utf8.count <= Policy.maxRecord else { throw invalid }
        try Details.validateAttributes(proposed.attributes)
        var next = original
        if original.body.utf8.elementsEqual(proposed.body.utf8) {
            let value = BoardStatus.value(in: proposed)
            guard value != BoardStatus.value(in: original) else { throw invalid }
            next = try BoardStatus.updating(original, to: value)
        } else {
            guard ChecklistParser.isSingleToggle(from: original.body, to: proposed.body) else { throw invalid }
            next.body = proposed.body
        }
        guard proposed == next else { throw invalid }
        return next
    }
}
