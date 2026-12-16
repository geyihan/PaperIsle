import Foundation
import OSLog

enum TabManagementPolicy {
    static let pin = "固定标签", unpin = "取消固定", pinned = "已固定", pinIcon = "pin.fill"
    static let closeOthers = "关闭其他标签"
    static let closeHelp = "保留固定、未保存和需要核对的标签"
    static func result(closed: Int, protected: Int) -> String {
        let summary = "已关闭 \(closed) 个标签"
        return protected > .zero ? summary + "，另保留 \(protected) 个固定、未保存或需核对的标签。" : summary
    }
}

extension EditorTabState {
    /// Keep unfinished notes, including new empty notes without a restoration
    /// record, and any session awaiting an explicit decision or input commit.
    func closableOthers(keeping target: EditorSession) -> [EditorSession] {
        guard tabs.contains(where: { $0 === target }) else { return [] }
        return tabs.filter { tab in
            tab !== target && !pinned.contains(tab.id) && tab.existing &&
                !tab.needsDecision && !tab.pendingInput && !tab.closing && !tab.sourceChanged &&
                tab.error.isEmpty && tab.draftIssue.isEmpty
        }
    }

    mutating func closeOthers(keeping target: EditorSession, history: inout ClosedEditors,
                              shelves: [Shelf]) -> [EditorSession] {
        let closing = closableOthers(keeping: target)
        // Never select intermediate neighbours. A background tab counts as
        // visited only if it is actually displayed when the batch completes.
        if closing.contains(where: { $0.id == selection }) { select(target.id) }
        // Reopening the stack from left to right restores the old slot indices.
        for tab in closing.reversed() {
            history.remember(tab, in: self, shelves: shelves)
            remove(tab)
        }
        return closing
    }
}

extension Workspace {
    @discardableResult
    func toggleEditorPin(_ tab: EditorSession) -> Bool {
        guard panel == nil, canSwitchEditor, editorTabs.contains(where: { $0 === tab }),
              tabState.togglePin(tab.id) else { return false }
        Desktop.log.info("Changed pinned tabs, count \(self.tabState.pinned.count, privacy: .public)")
        return true
    }

    func canCloseOtherEditors(keeping target: EditorSession) -> Bool {
        panel == nil && canSwitchEditor && !tabState.closableOthers(keeping: target).isEmpty
    }

    func closeOtherEditors(keeping target: EditorSession) {
        guard panel == nil, canSwitchEditor else { return }
        var state = tabState, history = recentlyClosed
        let closed = state.closeOthers(keeping: target, history: &history, shelves: shelves)
        guard !closed.isEmpty else { return }
        for session in closed { session.detach() }
        recentlyClosed = history
        tabState = state
        let protected = state.tabs.count - EditorTabTransfer.single
        notify(TabManagementPolicy.result(closed: closed.count, protected: protected))
        Desktop.log.info("Closed other tabs, closed \(closed.count, privacy: .public), protected \(protected, privacy: .public)")
    }
}
