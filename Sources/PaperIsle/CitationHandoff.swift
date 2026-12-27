import Foundation
import IsleCore
import IsleStorage
import OSLog

/// A confirmed preview can create pending editor input only. No storage
/// mutation, save, automatic merge or fallback destination is permitted here.
struct CitationHandoff: Sendable {
    static let blocked = Problem("原文或笔记正在编辑、已有草稿或暂时无法写入。请先核对编辑状态。")
    let preview: CitationUpdate
    private let home: URL
    private let selection: SemanticSelection
    private let scope: CitationPanelStamp
    private let documents: [EntryKey: CitationDocument]
    private let drafts: DraftStore

    @MainActor init(_ preview: CitationUpdate, in model: Workspace) throws {
        self.preview = preview
        home = model.files.home
        selection = SemanticPanelSession.capture(model)
        scope = CitationPanelStamp(model)
        guard let store = model.drafts else { throw Self.blocked }
        drafts = store
        var targets = [preview.note.id: preview.note]
        for edit in preview.changes {
            guard edit.finding.canPropose, case .available(let source) = edit.finding.link.resolution,
                  edit.id.note == preview.note.id, source.id != preview.note.id else { throw CitationPolicy.stale }
            targets[source.id] = source
        }
        documents = targets
        try validate(model)
    }

    @MainActor private func validate(_ model: Workspace) throws {
        guard scope.ready, scope == CitationPanelStamp(model),
              scope.checked.isEmpty || scope.checked.contains(preview.note.id) else { throw CitationPolicy.stale }
        guard case .citationReview = model.panel, model.files.home == home,
              model.canSwitchEditor, model.activeEditorID == nil, model.writingReader?.writing == nil,
              !model.editors.draftWrites.busy, let store = model.drafts,
              store.items.count < DraftPolicy.maxItems, preview.note.entry.mode.writable,
              !store.items.contains(where: { documents[EntryKey(library: $0.libraryID, document: $0.documentID)] != nil })
        else { throw Self.blocked }
        for (key, document) in documents {
            guard model.markdownNotices[key.library] == nil, let current = model.materialEntry(key),
                  current.library.root == document.entry.library.root,
                  ReadingRevision(current) == ReadingRevision(document.entry),
                  CitationDocument(entry: current).stable else { throw CitationPolicy.stale }
            if let tab = model.editor(for: key),
               key == preview.note.id || tab.needsDecision || tab.pendingInput || tab.sourceChanged || tab.closing {
                throw Self.blocked
            }
        }
    }

    /// Run on the worker. Read only the reviewed notes and originals under
    /// the existing library locks. A partial verification cannot be applied.
    struct Verified: Sendable {
        fileprivate let handoff: CitationHandoff

        @MainActor func open(in model: Workspace) throws {
            try handoff.open(in: model)
        }
    }

    func verify() throws -> Verified {
        try Task.checkCancellation()
        let refreshed = try CitationUpdate(chosen: preview.changes.map(\.finding), selection: selection)
        guard refreshed.body.utf8.elementsEqual(preview.body.utf8) else { throw CitationPolicy.stale }
        do {
            let grouped = Dictionary(grouping: documents.values, by: { $0.id.library })
            for (libraryID, group) in grouped {
                try Task.checkCancellation()
                guard let first = group.first else { throw CitationPolicy.stale }
                let keys = Set(group.map(\.id.document))
                let disk = try LibraryStore.loadSelection(at: first.entry.library.root, ids: keys)
                guard disk.id == libraryID, disk.documents.count == keys.count,
                      Set(disk.documents.map(\.id)) == keys else { throw CitationPolicy.stale }
                for doc in disk.documents {
                    try Task.checkCancellation()
                    guard let expected = documents[EntryKey(library: libraryID, document: doc.id)],
                          expected.matches(Entry(library: disk, mode: expected.entry.mode, doc: doc))
                    else { throw CitationPolicy.stale }
                }
            }
        } catch {
            try Task.checkCancellation()
            Policy.logger.error("Citation handoff rejected a changed library snapshot")
            throw CitationPolicy.stale
        }
        try Task.checkCancellation()
        do { try drafts.verifyArchiveSnapshot(in: home) }
        catch { throw Self.blocked }
        try Task.checkCancellation()
        return Verified(handoff: self)
    }

    @MainActor private func open(in model: Workspace) throws {
        try Task.checkCancellation()
        try validate(model)
        let note = preview.note
        guard let entry = model.materialEntry(note.id), note.matches(entry) else { throw CitationPolicy.stale }
        model.openEditor(entry.library, entry.doc, [])
        guard let editor = model.activeEditor, editor.key == note.id, editor.existing,
              !editor.isReadOnly, !editor.hasEdits, !editor.sourceChanged,
              editor.input.body.utf8.elementsEqual(note.entry.doc.body.utf8) else { throw Self.blocked }
        editor.input.body = preview.body
        Policy.logger.info("Opened confirmed citation changes as unsaved editor input")
    }
}
