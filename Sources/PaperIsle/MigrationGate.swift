import Foundation
import IsleCore
import IsleStorage
import OSLog

enum MigrationGate {
    private static let pending = Problem("此库还有本机草稿。请先核对并处理草稿箱中的相关笔记，再切换存储格式。")
    static let editing = Problem("请先关闭此库的标签页，并结束当前的编辑或写作操作，再切换存储格式。")

    static func check(_ drafts: DraftStore?, for id: UUID) throws {
        guard let drafts else { throw DraftPolicy.unavailable }
        guard !drafts.items.contains(where: { $0.libraryID == id }) else { throw pending }
    }

    /// Run on both migration and rollback, after validating the two locked
    /// libraries. A failed swap must never reinstate a previously revoked grant.
    static func checkDraftsAndRevoke(_ id: UUID, home: URL) throws {
        try Task.checkCancellation()
        try check(DraftStore.load(home: home), for: id)
        try Task.checkCancellation()
        try MCPAccess.revoke(id: id, home: home)
        Desktop.log.info("Migration draft check and access revocation completed")
    }
}

extension Workspace {
    /// The caller owns inProgress and the draft queue during the final check.
    /// An unsaved tab can change its destination while retaining its opening root.
    func requireMigrationReady(_ library: Library) throws {
        guard let live = writable.first(where: { $0.id == library.id })?.library,
              live.root == library.root, live.revision == library.revision,
              live.markdownNative == library.markdownNative, live.hierarchical == library.hierarchical
        else { throw WritingPolicy.organizationUnavailable }
        guard !leavingEditors, closingEditor == nil, !writingActive, !writingClipping, writingReader?.writing == nil,
              !editorTabs.contains(where: { tab in
                  tab.closing || tab.pendingInput || tab.key.library == library.id ||
                      tab.openedRoot == library.root || tab.restorationDraft?.libraryID == library.id
              })
        else { throw MigrationGate.editing }
        try MigrationGate.check(drafts, for: library.id)
    }
}
