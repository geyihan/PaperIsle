import SwiftUI
import OSLog

/// A short in-memory stack of references. Closing an editor always releases
/// its text view and undo manager, even when the tab can be reopened.
struct ClosedEditors {
    static let label = "重新打开关闭的标签"
    static let shortcut: KeyEquivalent = "t"
    static let limit = 12
    static let unavailable = "这篇笔记或草稿已变化，无法恢复标签。可从知识库或草稿箱核对。"

    struct Entry {
        let reference: EditorWorkspace.Item
        let slot: Int
    }

    private(set) var items = [Entry]()

    @MainActor mutating func remember(_ tab: EditorSession, in state: EditorTabState, shelves: [Shelf]) {
        guard let slot = state.tabs.firstIndex(where: { $0 === tab }),
              let shelf = shelves.first(where: { $0.id == tab.key.library && $0.mode.writable }),
              let reference = EditorWorkspace.Item(tab, library: shelf.library, pinned: state.pinned.contains(tab.id))
        else { return }
        forget(tab.key)
        items.append(Entry(reference: reference, slot: slot))
        if items.count > Self.limit { items.removeFirst() }
    }

    mutating func forget(_ key: EntryKey) { items.removeAll { $0.reference.key == key } }

    @MainActor mutating func reopen(in state: inout EditorTabState, shelves: [Shelf],
                                    drafts: [DraftRecord]) -> EditorSession? {
        guard let entry = items.popLast() else { return nil }
        let item = entry.reference
        guard state.editor(for: item.key) == nil,
              let session = item.resolve(in: shelves, drafts: drafts),
              !state.tabs.contains(where: { $0.id == session.id }) else { return nil }
        state.open(session)
        if item.pinned == true { state.togglePin(session.id) }
        // Other tabs may have been pinned or unpinned since this one closed.
        let start = item.pinned == true ? .zero : state.pinned.count
        let end = item.pinned == true ? state.pinned.count : state.tabs.count
        let slot = min(max(start, entry.slot), end - TabPolicy.next)
        state.move(session.id, onto: state.tabs[slot].id)
        return session
    }
}

extension Workspace {
    var canReopenEditor: Bool {
        !recentlyClosed.items.isEmpty && panel == nil && !plannerHomeLocked && canSwitchEditor && drafts != nil
    }

    func reopenEditor() {
        guard canReopenEditor, !plannerHomeHasSheet, let drafts else { return }
        var state = tabState
        guard let session = recentlyClosed.reopen(in: &state, shelves: shelves, drafts: drafts.items) else {
            notify(ClosedEditors.unavailable)
            Desktop.log.warning("Skipped unavailable closed editor")
            return
        }
        session.attach(to: self)
        tabState = state
        Desktop.log.info("Reopened closed editor")
    }
}
