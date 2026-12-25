import Foundation
import IsleCore
import IsleStorage

/// Repair keeps the source fixed. Connect keeps the target fixed and asks for a source.
struct LinkRequest: Identifiable {
    enum Mode: Hashable {
        case repair(label: String?)
        case connect
    }
    let id = UUID()
    let entry: Entry
    let mode: Mode
}

/// Only previewed operations can be committed. The mounted snapshot remains authoritative.
struct LinkProposal: Sendable {
    let source: Entry
    let change: WikiLinks.Change
    let preview: WikiLinks.Preview

    private init(source: Entry, change: WikiLinks.Change, preview: WikiLinks.Preview) {
        self.source = source
        self.change = change
        self.preview = preview
    }

    static func make(change: WikiLinks.Change, source: Entry) throws -> Self {
        try Task.checkCancellation()
        guard source.mode.writable else { throw Problem("这个知识库只读，无法修改链接。") }
        guard let saved = source.library.documents.first(where: { $0.id == source.doc.id }),
              saved == source.doc, saved.body.utf8.elementsEqual(source.doc.body.utf8)
        else { throw InlineEdit.stale }
        let preview = try WikiLinks.preview(change, sourceID: saved.id, in: source.library)
        // Markdown formatting can hide a literal label. Never publish an invisible
        // binding or silently affect fewer occurrences than the preview announces.
        let sample = Entry(library: source.library, mode: source.mode, doc: preview.document)
        let page = ReadingPage(entry: sample, sourceID: nil)
        guard page.referenceCounts[preview.label] == preview.occurrences,
              preview.document.references[preview.label] == preview.targetID else {
            throw Problem("阅读器无法准确定位这个链接，请检查链接附近的 Markdown 格式。")
        }
        return Self(source: source, change: change, preview: preview)
    }

    func save(in shelf: Shelf, drafts: DraftStore, home: URL = Desktop.home) throws -> Library {
        try Task.checkCancellation()
        let original = try InlineEdit.mountedDocument(for: source, in: shelf)
        // A copied library can share document IDs with the source library. Check
        // the identity and exact snapshot of the target in the mounted library.
        guard let priorTarget = source.library.documents.first(where: { $0.id == preview.targetID }),
              let liveTarget = shelf.library.documents.first(where: { $0.id == preview.targetID }),
              priorTarget == liveTarget, priorTarget.body.utf8.elementsEqual(liveTarget.body.utf8),
              source.library.folders == shelf.library.folders else { throw InlineEdit.stale }
        let live = Entry(library: shelf.library, mode: shelf.mode, doc: original)
        let checked = try Self.make(change: change, source: live).preview
        guard checked.targetID == preview.targetID, checked.priorID == preview.priorID,
              checked.label == preview.label, checked.appended == preview.appended,
              checked.occurrences == preview.occurrences, checked.document == preview.document,
              checked.document.body.utf8.elementsEqual(preview.document.body.utf8) else { throw InlineEdit.stale }
        try InlineEdit.requireNoDraft(for: live.id, drafts: drafts, home: home)
        try Task.checkCancellation()
        return try DocumentHistory.save(checked.document, in: shelf.library, links: .manual(change), at: home)
    }
}
