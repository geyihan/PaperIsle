import SwiftUI
import IsleCore
import OSLog

/// An editor displayed in the library uses the same writer, undo stack and
/// recovery queue as an explicit tab. Only an explicit tab belongs on the strip.
struct LibraryEditing {
    let sessionID: UUID
    let temporary: Bool
    var returnToFolder = false
}

enum LibraryArticleUI {
    static let back = "返回文件夹"
    static let read = "阅读"
    static let pending = "这篇文章有本机草稿。核对版本后可继续编辑。"
    static let review = "核对草稿"
    static let edit = "编辑"
    static let editHelp = "在当前页面编辑 ⌘E"
    static let editing = "正在编辑"
    static let draft = "当前显示已保存的正文。有未保存的修改。"
    static let resume = "继续编辑"
    static let kept = "未保存的修改已保留在写作标签中。"
}

extension Workspace {
    var libraryEditor: EditorSession? {
        guard let presentation = editors.libraryEditing, let session = activeEditor,
              session.id == presentation.sessionID else { return nil }
        return session
    }

    var libraryVisible: Bool { activeEditorID == nil || libraryEditor != nil }
    var visibleEditorTabs: [EditorSession] {
        guard let current = editors.libraryEditing, current.temporary else { return editorTabs }
        return editorTabs.filter { $0.id != current.sessionID }
    }
    var visibleTabSelection: UUID? { libraryEditor == nil ? activeEditorID : nil }

    // Only callers that verified the row against its current mount may enter here.
    func presentFolderArticle(_ entry: Entry, opening: TabOpening) {
        if opening == .background { openVerifiedArticle(entry, opening: opening); return }
        guard showingHome, browsing, activeEditorID == nil, panel == nil, canSwitchEditor,
              entry.library.id == scope.libraryID else { return }
        displayLibraryArticle(entry)
        guard entry.mode.writable else { return }
        // Do not present a sheet on a normal click. An unclaimed draft needs
        // an explicit version choice before we can safely create a writer.
        if editor(for: entry.id) == nil && hasArticleDraft(entry.id) { return }
        beginLibraryEditing(entry)
    }

    func hasArticleDraft(_ key: EntryKey) -> Bool {
        drafts?.items.contains {
            $0.existing && $0.libraryID == key.library && $0.documentID == key.document
        } == true
    }

    func displayLibraryArticle(_ entry: Entry) {
        let opened = browsing || current != entry.id
        selection.search.cancelAutoOpen()
        if browsing { selection.focus = false }
        selection.checked.removeAll()
        selection.current = entry.id
        selection.article = entry
        selection.browsing = false
        if opened { recordReadingVisit(entry.id) }
        Desktop.log.debug("Selected library article in current catalogue")
    }

    func openFolderTab(_ entry: Entry, preview: FolderPreview?) {
        guard canSwitchEditor, panel == nil, activeEditorID == nil, browsing, showingHome,
              let live = folderArticle(entry, preview: preview) else {
            notify(FolderBrowsePolicy.staleArticle)
            return
        }
        openVerifiedArticle(live, opening: .foreground)
    }

    func openFolderShortcut(_ entry: Entry, folder: UUID, opening: TabOpening) {
        guard canSwitchEditor, panel == nil, activeEditorID == nil, browsing, showingHome,
              scope == .folder(entry.library.id, folder), let shelf = scopedShelf,
              local.shortcuts?.contains(.init(entry: entry.id, folder: folder)) == true,
              let live = FolderBrowsePolicy.current(entry, in: shelf, scope: .place(shelf.id, entry.doc.folderID))
        else { notify(FolderBrowsePolicy.staleArticle); return }
        presentFolderArticle(live, opening: opening)
    }

    func articleForHistory(_ key: EntryKey) -> Entry? {
        guard showingHome, let shelf = scopedShelf, key.library == shelf.id,
              let doc = shelf.library.documents.first(where: { $0.id == key.document }) else { return nil }
        return Entry(library: shelf.library, mode: shelf.mode, doc: doc)
    }

    // History back/forward inside one immutable folder must not discard its
    // loaded grid and launch a second search. Other scopes use normal restore.
    func restoreFolderArticle(_ page: BrowsePage) -> Bool {
        guard showingHome, page.scope == scope, page.surface == surface, page.filters == filters,
              page.query == query, !busySearching, selection.folderResultScope == scope
        else { return false }
        if let key = page.reader {
            guard let entry = articleForHistory(key) else { return false }
            selection.current = key
            selection.article = entry
            selection.browsing = false
            selection.focus = page.focus
        } else { showDirectory() }
        selection.checked.removeAll()
        return true
    }

    func editCurrentArticle(_ entry: Entry) {
        guard !browsing, activeEditorID == nil, panel == nil, canSwitchEditor, entry.mode.writable,
              let selected, selected.id == entry.id, let shelf = shelves.first(where: { $0.id == entry.library.id }),
              let live = FolderBrowsePolicy.current(entry, in: shelf, scope: .place(shelf.id, entry.doc.folderID))
        else { notify(FolderBrowsePolicy.staleArticle); return }
        beginLibraryEditing(live)
    }

    // Both entry points have verified the exact mount and document revision.
    // Activate the editor synchronously so SwiftUI never mounts a reader first.
    private func beginLibraryEditing(_ live: Entry) {
        let existing = editor(for: live.id)
        if let existing {
            guard !existing.isReadOnly, existing.openedRoot == live.library.root, existing.existing,
                  existing.acceptsCommandTarget(live.library) else { notify(FolderBrowsePolicy.staleArticle); return }
            // Mark this activation before selecting the writer. The library
            // already recorded the visit even if it was a pending background tab.
            editors.libraryEditing = LibraryEditing(sessionID: existing.id, temporary: false)
            tabState.select(existing.id)
        } else {
            guard drafts != nil, !editors.draftWrites.busy else {
                notify(FolderBrowsePolicy.checkDrafts)
                return
            }
            edit(live)
            guard let session = activeEditor, session.key == live.id else { return }
            editors.libraryEditing = LibraryEditing(sessionID: session.id, temporary: true)
        }
        Desktop.log.info("Editing in library, reused writer: \(existing != nil, privacy: .public)")
    }

    func endArticleEditing(returnToFolder: Bool = false) {
        guard let session = libraryEditor, panel == nil, canSwitchEditor else { return }
        if editors.libraryEditing?.temporary == true {
            // Keep the standard save, keep draft, discard and cancel decisions.
            if session.needsDecision { closeEditor(session, returnToFolder: returnToFolder) }
            else { releaseEditor(session) }
        } else { tabState.select(nil) }
    }

    func changeSidebarQuery(_ text: String) {
        showDirectory()
        guard !showingPlannerHome, browsing, activeEditorID == nil else { return }
        query = text
    }

    func returnToLibrary() {
        guard panel == nil, canSwitchEditor else { return }
        if showingPlannerHome { closePlannerHome() }
        else if libraryVisible { showDirectory() }
        else { activateEditor(nil) }
    }

    // Called only when changing the selected writer. Never leave a hidden dirty
    // session behind if a different command (sidebar, file open, etc.) wins.
    func leavingLibraryEditor(_ presentation: LibraryEditing, in next: inout EditorTabState) {
        editors.libraryEditing = nil
        guard presentation.temporary, let tab = next.tabs.first(where: { $0.id == presentation.sessionID }) else { return }
        if tab.needsDecision || tab.pendingInput {
            notify(LibraryArticleUI.kept)
        } else {
            tab.detach()
            next.remove(tab)
        }
    }
}

struct LibraryArticleDraftHint: View {
    @ObservedObject var model: Workspace
    @ObservedObject var editor: EditorSession
    let entry: Entry

    var body: some View {
        if editor.needsDecision && !editor.isReadOnly {
            LibraryArticleNotice(model: model, entry: entry, text: LibraryArticleUI.draft, action: LibraryArticleUI.resume)
        }
    }
}

struct LibraryArticleNotice: View {
    @ObservedObject var model: Workspace
    let entry: Entry
    let text: String
    let action: String

    var body: some View {
        HStack {
            Text(text).font(.callout).foregroundStyle(Ink.secondary)
            Spacer()
            Button(action) { model.editCurrentArticle(entry) }
                .disabled(!entry.mode.writable || model.inProgress)
        }
        .padding(.horizontal, MistLayout.toolbarInset).padding(.vertical, MistLayout.interval)
        .background(Ink.wash)
    }
}
