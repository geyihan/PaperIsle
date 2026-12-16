import Foundation
import IsleCore

enum SiblingOrder {
    static func placing(_ moving: Set<UUID>, by target: UUID, after: Bool, in ids: [UUID]) throws -> [UUID] {
        guard !moving.isEmpty, !moving.contains(target), moving.isSubset(of: Set(ids)),
              Set(ids).count == ids.count else { throw Problem("仅能调整同一目录下的项目顺序。") }
        var sorted = ids.filter { !moving.contains($0) }
        guard let position = sorted.firstIndex(of: target) else { throw Problem("排序目标已失效。") }
        sorted.insert(contentsOf: ids.filter(moving.contains), at: after ? position + 1 : position)
        return sorted
    }
}

extension Workspace {
    func togglePin(_ key: Scope) {
        guard case let .folder(library, id) = key, indexes[library]?.byID[id] != nil else { return }
        update { state in
            var pins = state.pinned ?? []
            if pins.contains(key) { pins.removeAll { $0 == key } }
            else { pins.append(key) }
            state.pinned = pins
        }
    }

    func applyOrder(_ change: LibraryChange, in library: Library) {
        guard !inProgress, panel == nil else { return }
        Task {
            do { try await organize(change, in: library) }
            catch { report(error) }
        }
    }

    func folderDrop(_ items: [DocumentTransfer], on shelf: Shelf, target: LibraryFolder,
                    y: CGFloat, height: CGFloat = BrowserLayout.folderHeight) -> Bool {
        guard panel == nil, !inProgress, y.isFinite, height.isFinite, height > .zero,
              items.count == 1, let transfer = items.first else { return false }
        if let moved = transfer.folderID, transfer.ids.isEmpty, shelf.id == transfer.libraryID,
           shelf.library.revision == transfer.revision, shelf.mode.writable, moved != target.id,
           let index = indexes[shelf.id], let source = index.byID[moved], source.parentID == target.parentID {
            let siblings = index.branches[target.parentID] ?? []
            do {
                let ids = try SiblingOrder.placing([moved], by: target.id, after: y >= height * FolderPageLayout.midpoint, in: siblings.map(\.id))
                applyOrder(.orderFolders(target.parentID, ids), in: shelf.library)
                return true
            } catch { report(error); return false }
        }
        return drop(items, on: shelf, folder: target.id)
    }

    func documentDrop(_ items: [DocumentTransfer], by target: Entry, after: Bool) -> Bool {
        guard panel == nil, !inProgress, items.count == 1, let transfer = items.first, transfer.folderID == nil,
              transfer.libraryID == target.library.id, transfer.revision == target.library.revision,
              target.mode.writable, !transfer.ids.contains(target.doc.id) else { return false }
        do {
            let folder = target.doc.folderID
            let order = showingHome ? folderOrder(in: .place(target.library.id, folder)) : (local.order ?? .latest)
            let siblings = target.library.documents.filter { $0.folderID == folder }
                .map { Entry(library: target.library, mode: target.mode, doc: $0) }
                .sorted(by: order.precedes)
            let ids = try SiblingOrder.placing(transfer.ids, by: target.doc.id, after: after, in: siblings.map(\.doc.id))
            applyOrder(.orderDocuments(folder, ids), in: target.library)
            return true
        } catch { report(error); return false }
    }

    func openFolder(_ key: Scope) {
        guard let id = key.libraryID, let index = indexes[id],
              key.folderID.map({ index.byID[$0] != nil }) != false else {
            notify(FolderBrowsePolicy.unavailable)
            return
        }
        setScope(key, surface: .home)
    }
}
