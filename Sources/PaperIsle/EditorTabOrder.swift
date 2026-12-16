import CoreTransferable
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Only opaque session identifiers travel inside the process, never text or
/// file URLs. A tab closed and reopened from a draft can reuse its identifier.
struct EditorTabTransfer: Codable, Transferable {
    private static let type = UTType(exportedAs: "local.paperisle.mac.editor-tab", conformingTo: .data)
    static let single = 1
    let source: UUID?
    let version: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
    }
}

extension EditorTabState {
    func dragSource(_ items: [EditorTabTransfer]) -> UUID? {
        guard items.count == EditorTabTransfer.single, let item = items.first, item.version == orderVersion,
              let id = item.source, tabs.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// Unlike Control-Tab, a one-slot move never wraps across the tab strip.
    func adjacent(to id: UUID, by step: Int) -> UUID? {
        guard step == TabPolicy.previous || step == TabPolicy.next,
              let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let target = index + step
        guard tabs.indices.contains(target), pinned.contains(id) == pinned.contains(tabs[target].id) else { return nil }
        return tabs[target].id
    }
}

extension Workspace {
    var canArrangeEditors: Bool {
        editorTabs.count > EditorTabTransfer.single && panel == nil && canSwitchEditor
    }

    @discardableResult
    func moveEditor(_ id: UUID, onto target: UUID) -> Bool {
        guard canArrangeEditors, tabState.move(id, onto: target) else { return false }
        Desktop.log.info("Reordered editor tabs, count \(self.editorTabs.count, privacy: .public)")
        return true
    }
}
