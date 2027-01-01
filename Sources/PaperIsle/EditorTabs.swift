import SwiftUI
import IsleCore
import OSLog

enum TabPolicy {
    static let untitled = "未命名笔记"
    static let inUse = Problem("相关笔记正在标签页中编辑，请先关闭对应标签。")
    static let cleanup = "文档已保存，旧草稿暂未清理。"
    static let leaveTitle = "保留未保存的笔记？"
    static let exitChanged = "关闭期间笔记或输入状态发生变化，已取消关闭并保留标签。"
    static let keep = "全部保留为草稿"
    static let resume = "继续编辑"
    static let saveClose = "保存并关闭"
    static let draftClose = "保留草稿并关闭"
    static let discard = "放弃修改并删除本次草稿"
    static let previous = -1, next = 1
    static let closeKey = "w", saveKey = "s", newKey = "n"
    static let numberKeys = Array("123456789")
    static let middleButton = 2
    static let showTabsKey: KeyEquivalent = "\\"
    static let tabCode: UInt16 = 48
    static let keys: NSEvent.ModifierFlags = [.command, .control, .shift, .option]
    static let outlineKey: KeyEquivalent = "t", focusKey: KeyEquivalent = "f"
    static let cycleKeys: NSEvent.ModifierFlags = [.control, .shift]
}

enum TabOpening: Equatable {
    case foreground, background

    init(modifiers: NSEvent.ModifierFlags) {
        self = modifiers.intersection(TabPolicy.keys) == .command ? .background : .foreground
    }
}

/// Publish the order and selection together, including when closing the last
/// tab. The library is the nil selection and does not consume an editor slot.
@MainActor
struct EditorTabState {
    private(set) var tabs = [EditorSession]()
    private(set) var pinned = Set<UUID>()
    private(set) var pendingVisits = Set<UUID>()
    private(set) var selection: UUID? {
        didSet {
            if let selection { pendingVisits.remove(selection) }
        }
    }
    private(set) var orderVersion = UUID()
    var active: EditorSession? { tabs.first { $0.id == selection } }
    func editor(for key: EntryKey) -> EditorSession? { tabs.first { $0.key == key } }

    mutating func open(_ tab: EditorSession, opening: TabOpening = .foreground) {
        if let existing = editor(for: tab.key) ?? tabs.first(where: { $0.id == tab.id }) {
            if opening == .foreground { selection = existing.id }
            return
        }
        tabs.append(tab)
        orderVersion = UUID()
        switch opening {
        case .foreground: selection = tab.id
        case .background: pendingVisits.insert(tab.id)
        }
    }

    // Includes selecting a neighbour by closing its active sibling. An unopened
    // tab removed in the background never appears in recent visits.
    func firstVisit(after previous: EditorTabState) -> EntryKey? {
        guard let selection, selection != previous.selection, previous.pendingVisits.contains(selection),
              let active, previous.tabs.contains(where: { $0 === active }) else { return nil }
        return active.key
    }

    mutating func select(_ id: UUID?) {
        guard id == nil || tabs.contains(where: { $0.id == id }) else { return }
        selection = id
    }

    func neighbor(_ step: Int) -> UUID? {
        guard !tabs.isEmpty, step == TabPolicy.previous || step == TabPolicy.next else { return nil }
        let index = tabs.firstIndex { $0.id == selection }
        let start = index ?? (step == TabPolicy.next ? TabPolicy.previous : .zero)
        return tabs[(start + step + tabs.count) % tabs.count].id
    }

    /// Maintain a single contiguous prefix. Crossing its boundary always
    /// requires an explicit pin action, even for a drag already in flight.
    @discardableResult
    mutating func togglePin(_ id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let tab = tabs.remove(at: index)
        if pinned.remove(id) == nil {
            tabs.insert(tab, at: pinned.count)
            pinned.insert(id)
        } else {
            tabs.insert(tab, at: pinned.count)
        }
        orderVersion = UUID()
        return true
    }

    /// The destination is the final slot. Only the range between the two
    /// sessions shifts, and the selected session (or library) stays selected.
    @discardableResult
    mutating func move(_ id: UUID, onto target: UUID) -> Bool {
        guard id != target, pinned.contains(id) == pinned.contains(target),
              let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == target }) else { return false }
        let session = tabs.remove(at: from)
        tabs.insert(session, at: to)
        orderVersion = UUID()
        return true
    }

    /// Publish the independent draft in the same slot without momentarily
    /// selecting or mounting a neighboring editor.
    mutating func replaceActive(_ prior: EditorSession, with copy: EditorSession) throws {
        guard active === prior, let index = tabs.firstIndex(where: { $0 === prior }),
              editor(for: copy.key) == nil, !tabs.contains(where: { $0.id == copy.id })
        else { throw DraftPolicy.stale }
        tabs[index] = copy
        if pinned.remove(prior.id) != nil { pinned.insert(copy.id) }
        selection = copy.id
        orderVersion = UUID()
    }

    // A clean editor gets a fresh undo stack. Dirty sessions stay mounted
    // against their old document and are checked by WorkspaceEditors.
    mutating func refreshMarkdown(from previous: Shelf, to shelf: Shelf, model: Workspace) {
        guard previous.mount == shelf.mount, previous.library.markdownNative, shelf.library.markdownNative else { return }
        for index in tabs.indices {
            let tab = tabs[index]
            guard tab.key.library == shelf.id, tab.openedRoot == shelf.library.root,
                  tab.existing, !tab.closing, !tab.pendingInput, !tab.needsDecision,
                  let document = shelf.library.documents.first(where: { $0.id == tab.key.document }) else { continue }
            let next: EditorSession
            if tab.isReadOnly {
                let entry = Entry(library: shelf.library, mode: shelf.mode, doc: document)
                guard tab.reading?.resolve(in: [previous]) != nil,
                      let reader = EditorSession(reading: entry, in: [shelf]) else { continue }
                next = reader
            } else {
                guard shelf.mode.writable, tab.original != document ||
                        !tab.original.body.utf8.elementsEqual(document.body.utf8) else { continue }
                next = EditorSession(library: shelf.library, document: document, files: [])
                next.resumePosition = EditorPosition.capture(tab) ?? tab.resumePosition
                tab.detach()
                next.attach(to: model)
            }
            tabs[index] = next
            if pinned.remove(tab.id) != nil { pinned.insert(next.id) }
            if pendingVisits.remove(tab.id) != nil { pendingVisits.insert(next.id) }
            if selection == tab.id { selection = next.id }
            orderVersion = UUID()
        }
    }

    mutating func remove(_ tab: EditorSession) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        pendingVisits.remove(tab.id)
        pinned.remove(tab.id)
        tabs.remove(at: index)
        orderVersion = UUID()
        guard selection == tab.id else { return }
        selection = tabs.isEmpty ? nil : tabs[min(index, tabs.count - TabPolicy.next)].id
    }
}

@MainActor
final class DraftWriteQueue {
    private(set) var busy = false
    private var writers = [CheckedContinuation<Void, Never>]()

    func reserve() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    func acquire() async {
        if !reserve() { await withCheckedContinuation { writers.append($0) } }
    }

    func release() {
        if writers.isEmpty { busy = false }
        else { writers.removeFirst().resume() }
    }
}

extension Workspace {
    var editorTabs: [EditorSession] { tabState.tabs }
    var activeEditorID: UUID? { tabState.selection }
    var activeEditor: EditorSession? { tabState.active }
    func editor(for key: EntryKey) -> EditorSession? { tabState.editor(for: key) }

    private var editorActionsIdle: Bool { !leavingEditors && editorWritesIdle }

    private var editorWritesIdle: Bool {
        !inProgress && closingEditor == nil && editors.batchTarget == nil &&
            !editorTabs.contains(where: { $0.closing })
    }

    private var markedResponder: NSTextView? {
        guard let view = NSApp?.keyWindow?.firstResponder as? NSTextView, view.hasMarkedText() else { return nil }
        return view
    }

    var canSwitchEditor: Bool {
        editorActionsIdle && !planner.homeDraft && activeEditor?.pendingInput != true && markedResponder == nil
    }

    // The sidebar stays live during in-place editing. A field editor can
    // still own the only copy of a cell value or an IME composition.
    func leaveEditorForBrowsing() -> Bool {
        guard closePlannerHome() else { return false }
        guard let activeEditor else { return true }
        guard !activeEditor.pendingInput, markedResponder == nil else {
            notify(MarkdownPolicy.composition.localizedDescription)
            return false
        }
        tabState.select(nil)
        return true
    }

    // Check native buffers even on the fast path where no draft exists yet.
    // Reopen a hidden writer so the user can commit or cancel its input.
    func prepareEditorClose(_ target: EditorSession? = nil) -> Bool {
        guard editorActionsIdle else { return false }
        let candidates = target.map { [$0] } ?? editorTabs
        guard let blocked = candidates.first(where: \.pendingInput) else { return canSwitchEditor }
        if panel == nil, activeEditor?.pendingInput != true {
            if let responder = markedResponder {
                guard let view = blocked.markdown?.view,
                      responder === view || view.inlineTable.ownsEditor(responder) else { return false }
            }
            tabState.select(blocked.id)
            Desktop.log.info("Restored a background editor with pending input before close")
        }
        notify(MarkdownPolicy.composition.localizedDescription)
        return false
    }

    /// All document-producing routes converge here, including routes coming
    /// from another sheet. Keep one writer per library/document, never per title.
    func openEditor(_ library: Library, _ document: Document, _ files: [URL],
                    recovered: DraftRecord? = nil, asCopy: Bool = false, opening: TabOpening = .foreground) {
        guard canSwitchEditor else { NSSound.beep(); return }
        let key = EntryKey(library: library.id, document: document.id)
        if let existing = editor(for: key) {
            if !asCopy, let recovered, existing.id != recovered.id {
                errorMessage = TabPolicy.inUse.message
                panel = nil
                return
            }
            if opening == .foreground { openEditorTab(existing) }
            return
        }
        if !asCopy, let recovered, let tab = editorTabs.first(where: { $0.id == recovered.id }) {
            if opening == .foreground { openEditorTab(tab) }
            return
        }
        guard let live = writable.first(where: { $0.id == library.id && $0.library.root == library.root })?.library,
              live.revision == library.revision,
              document.folderID.map({ id in live.folders.contains { $0.id == id } }) != false,
              files.count <= Policy.maxFiles,
              files.allSatisfy({ $0.isFileURL && !$0.hasDirectoryPath && Policy.extensions.contains($0.pathExtension.lowercased()) })
        else {
            errorMessage = WritingPolicy.stale.message
            return
        }
        if let original = live.documents.first(where: { $0.id == document.id }),
           original != document || !original.body.utf8.elementsEqual(document.body.utf8) {
            errorMessage = WritingPolicy.stale.message
            return
        }
        let session = EditorSession(library: live, document: document, files: files, recovered: recovered, asCopy: asCopy)
        panel = nil
        recentlyClosed.forget(session.key)
        tabState.open(session, opening: opening)
        session.attach(to: self)
        Desktop.log.info("Opened editor tab, count \(self.editorTabs.count, privacy: .public)")
    }

    func openEditorTab(_ session: EditorSession) {
        guard canSwitchEditor, editorTabs.contains(where: { $0 === session }) else { return }
        panel = nil
        tabState.select(session.id)
    }

    func activateEditor(_ id: UUID?) {
        if let libraryEditor, id == libraryEditor.id, editors.libraryEditing?.temporary == false,
           panel == nil, canSwitchEditor {
            editors.libraryEditing = nil
            return
        }
        guard id != activeEditorID || showingPlannerHome else { return }
        guard panel == nil, canSwitchEditor,
              id == nil || editorTabs.contains(where: { $0.id == id }),
              closePlannerHome() else { NSSound.beep(); return }
        tabState.select(id)
    }

    func cycleEditor(_ step: Int) {
        if let target = tabState.neighbor(step) { activateEditor(target) }
    }

    func closeEditor(_ target: EditorSession? = nil, returnToFolder: Bool = false) {
        if target == nil, libraryEditor != nil {
            returnToLibrary()
            return
        }
        guard let tab = target ?? activeEditor, editorTabs.contains(where: { $0 === tab }),
              panel == nil, prepareEditorClose(tab) else { NSSound.beep(); return }
        if tab.needsDecision {
            activateEditor(tab.id)
            if libraryEditor === tab { editors.libraryEditing?.returnToFolder = returnToFolder }
            closingEditor = tab
        } else {
            releaseEditor(tab, remember: true)
        }
    }

    func releaseEditor(_ session: EditorSession, remember: Bool = false) {
        guard editorTabs.contains(where: { $0 === session }) else { return }
        let returning = libraryEditor === session
        let showFolder = returning && editors.libraryEditing?.returnToFolder == true
        if remember && !returning { recentlyClosed.remember(session, in: tabState, shelves: shelves) }
        session.detach()
        var next = tabState
        if returning { next.select(nil) }
        next.remove(session)
        tabState = next
        if closingEditor === session { closingEditor = nil }
        if showFolder { showDirectory() }
        Desktop.log.info("Closed editor tab, count \(self.editorTabs.count, privacy: .public)")
    }

    func verifyEditorDrafts(_ records: [DraftRecord]) async throws {
        guard !records.isEmpty else { return }
        guard let store = drafts else { throw DraftPolicy.unavailable }
        try await Task.detached(priority: .userInitiated) { try store.verify(records) }.value
    }

    /// Capture the exact list before starting the async write. Even if a later
    /// tab fails, no tab has been detached and all unsaved text is still there.
    func stageEditorTabs() async -> Bool {
        guard prepareEditorClose() else { return false }
        let tabs = editorTabs
        let inputs = tabs.map(\.input)
        leavingEditors = true
        defer { leavingEditors = false }
        for tab in tabs {
            do { try await tab.stageForExit() }
            catch {
                tabState.select(tab.id)
                Desktop.log.error("Failed to checkpoint editor tabs")
                return false
            }
        }
        let records = tabs.map(\.restorationDraft)
        do { try await verifyEditorDrafts(records.compactMap { $0 }) }
        catch { report(error); return false }
        // A native edit may arrive while another tab is being staged or the
        // archive is being verified. Keep this final check on the main actor
        // with no suspension or additional disk read before releasing tabs.
        guard !Task.isCancelled, editorWritesIdle, !planner.homeDraft, !planner.planWrites.busy, markedResponder == nil,
              tabs.elementsEqual(editorTabs, by: { $0 === $1 }),
              tabs.indices.allSatisfy({ index in
                  tabs[index].readyForExit(since: inputs[index], verified: records[index])
              }) else {
            Desktop.log.warning("Editor state changed while staging drafts, cancelled close")
            notify(TabPolicy.exitChanged)
            return false
        }
        rememberEditorTabs()
        return true
    }

    func confirmEditorExit() -> Bool {
        let count = editorTabs.filter(\.needsDecision).count
        guard count > .zero else { return true }
        let alert = NSAlert()
        alert.messageText = TabPolicy.leaveTitle
        alert.informativeText = "有 \(count) 篇笔记尚未完成保存。文字、目录、标签与属性会保留在本机草稿箱。\(WritingPolicy.newAttachment)"
        alert.addButton(withTitle: TabPolicy.keep)
        let cancel = alert.addButton(withTitle: TabPolicy.resume)
        cancel.keyEquivalent = "\u{1B}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    func editorTermination(_ sender: NSApplication,
                           validateCapture: @escaping @MainActor () -> Bool = { true }) -> NSApplication.TerminateReply {
        guard !editorTabs.isEmpty else { return validateCapture() && stageFocusExit() ? .terminateNow : .terminateCancel }
        guard prepareEditorClose() else { return .terminateCancel }
        guard editorTabs.contains(where: \.needsDecision) else {
            rememberEditorTabs()
            return validateCapture() && stageFocusExit() ? .terminateNow : .terminateCancel
        }
        guard confirmEditorExit() else { return .terminateCancel }
        Task {
            let staged = await stageEditorTabs()
            sender.reply(toApplicationShouldTerminate: staged && validateCapture() && stageFocusExit())
        }
        return .terminateLater
    }
}
