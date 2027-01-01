import Foundation
import Observation
import IsleCore

/// Tab order and selection are a single snapshot. Every tab shares the same
/// draft queue with reload and organization, even while a write is suspended.
@MainActor @Observable
final class WorkspaceEditors {
    let tabHits = EditorTabHit.Registry()
    var tabState = EditorTabState()
    var libraryEditing: LibraryEditing?
    var recentlyClosed = ClosedEditors()
    var closingEditor: EditorSession?
    var leavingEditors = false
    var batchTarget: EditorSession?
    var showsWritingSidebar = false
    var directoryFits = true
    var directoryPopover = false

    func permitsSave(_ editor: EditorSession) -> Bool {
        (batchTarget ?? tabState.active) === editor && tabState.editor(for: editor.key) === editor
    }
    var reference: ReferenceTarget?
    let referenceFocus = ReferenceFocus()
    let referenceHistory = ReadingHistory(transient: true)
    var drafts: DraftStore?
    let draftWrites = DraftWriteQueue()

    func checkSources(in shelves: [Shelf]) {
        for tab in tabState.tabs where tab.existing && !tab.isReadOnly && !tab.closing {
            tab.checkSource(in: shelves.first(where: { $0.mode.writable && $0.id == tab.key.library })?.library)
        }
    }

    func replaceDraft(_ prior: DraftRecord?, with next: DraftRecord?, afterCommit: Bool = false) async throws {
        await draftWrites.acquire()
        defer { draftWrites.release() }
        guard let store = drafts else { throw DraftPolicy.unavailable }
        guard let id = prior?.id ?? next?.id, next == nil || id == next?.id else { throw DraftPolicy.stale }
        let actual = store.items.first { $0.id == id }
        guard actual == prior else { throw DraftPolicy.stale }
        // Swift string equality alone can equate different UTF-8 source bytes.
        if let actual, let prior, !actual.body.utf8.elementsEqual(prior.body.utf8) { throw DraftPolicy.stale }
        drafts = try await Task.detached(priority: .utility) {
            if let next { return try store.saving(next, replacingCommitted: afterCommit ? prior : nil) }
            return try store.removing(id)
        }.value
    }

    func saveApprovedNote(_ input: MCPNoteDraft, home: URL, consume: @escaping MCPNoteDraft.Consume) async throws {
        try Task.checkCancellation()
        await draftWrites.acquire()
        defer { draftWrites.release() }
        try Task.checkCancellation()
        guard let store = drafts else { throw DraftPolicy.unavailable }
        let work = Task.detached(priority: .userInitiated) {
            try input.save(in: store, home: home, consume: consume)
        }
        let result = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        drafts = result.drafts
        if !result.confirmed { throw MCPNoteDraft.receiptPending }
    }
}

extension Workspace {
    var drafts: DraftStore? { editors.drafts }
    var reference: ReferenceTarget? {
        get { editors.reference }
        set { editors.reference = newValue }
    }
    var referenceFocus: ReferenceFocus { editors.referenceFocus }
    var referenceHistory: ReadingHistory { editors.referenceHistory }
    var closingEditor: EditorSession? {
        get { editors.closingEditor }
        set { editors.closingEditor = newValue }
    }
    var leavingEditors: Bool {
        get { editors.leavingEditors }
        set { editors.leavingEditors = newValue }
    }
    var recentlyClosed: ClosedEditors {
        get { editors.recentlyClosed }
        set { editors.recentlyClosed = newValue }
    }
    var tabState: EditorTabState {
        get { editors.tabState }
        set {
            let previous = editors.tabState
            var next = newValue
            if let presentation = editors.libraryEditing, next.selection != presentation.sessionID {
                if let old = previous.active, let new = next.active, !new.isReadOnly,
                   new.key == old.key, new.openedRoot == old.openedRoot,
                   !next.tabs.contains(where: { $0 === old }) {
                    // A clean Markdown writer may be replaced after an external change.
                    editors.libraryEditing = LibraryEditing(sessionID: new.id, temporary: presentation.temporary)
                } else {
                    leavingLibraryEditor(presentation, in: &next)
                }
            }
            editors.tabState = next
            if next.selection != nil {
                finishPlannerHome()
                selection.search.cancelAutoOpen()
            }
            if reference != nil { reconcileReference(previous: previous) }
            if editors.libraryEditing == nil, let key = next.firstVisit(after: previous), containsDocument(key) {
                update { $0.recordVisit(key) }
            }
        }
    }

    func replaceDraft(_ prior: DraftRecord?, with next: DraftRecord?, afterCommit: Bool = false) async throws {
        try await editors.replaceDraft(prior, with: next, afterCommit: afterCommit)
    }
}
