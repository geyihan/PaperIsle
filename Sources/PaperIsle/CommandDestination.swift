import Foundation
import IsleCore
import OSLog

/// A command may inspect a read-only library even though a new note needs
/// somewhere writable. Never borrow a location or a tag from a hidden browser.
struct CommandDestination {
    struct Creation {
        let shelf: Shelf
        let folderID: UUID?
        let tags: [String]
    }

    let shelf: Shelf?
    let library: Shelf?
    let folderID: UUID?
    let creation: Creation?

    static let unavailable = "当前位置已失效或不可写，请核对保存位置和知识库挂载。"
    static let missing = Self(shelf: nil, library: nil, folderID: nil, creation: nil)

    func allowsPublication(of source: Shelf, folder: UUID?) -> Bool {
        guard let shelf, shelf.mode.writable, shelf.mode == source.mode else { return false }
        return shelf.id == source.id && shelf.library.root == source.library.root &&
            shelf.library.revision == source.library.revision && folderID == folder
    }

    @MainActor
    static func resolve(editor: EditorSession?, scope: Scope, current: EntryKey?, tag: String?,
                        shelves: [Shelf], indexes: [UUID: LibraryIndex]) -> Self {
        func unique(_ id: UUID?) -> Shelf? {
            guard let id else { return nil }
            let matches = shelves.filter { $0.id == id }
            guard matches.count == 1, let live = matches.first, live.library.root.isFileURL else { return nil }
            return live
        }
        func valid(_ folder: UUID?, in shelf: Shelf) -> Bool {
            guard let folder else { return true }
            return indexes[shelf.id]?.byID[folder] != nil
        }

        if let editor {
            guard !editor.closing, !editor.sourceChanged, let live = unique(editor.key.library) else { return .missing }
            if let reading = editor.reading {
                let folder = editor.original.folderID
                guard reading.belongs(to: live), valid(folder, in: live) else { return .missing }
                let local = shelves.filter { $0.mode == .local }
                let personal = local.count == 1 ? unique(local.first?.id) : nil
                return Self(shelf: live, library: live, folderID: folder,
                            creation: personal.map { Creation(shelf: $0, folderID: nil, tags: []) })
            }
            let folder = editor.input.folderID
            guard live.mode.writable, editor.acceptsCommandTarget(live.library),
                  valid(folder, in: live) else { return .missing }
            return Self(shelf: live, library: live, folderID: folder,
                        creation: Creation(shelf: live, folderID: folder, tags: []))
        }

        let scoped = unique(scope.libraryID)
        if scope.libraryID != nil {
            guard let scoped, valid(scope.folderID, in: scoped) else { return .missing }
        }
        // In global lists, export follows the selected document. A new folder
        // still uses the default writable library when no location is selected.
        let active = scope.libraryID == nil ? unique(current?.library) : scoped
        let writable = active.flatMap { $0.mode.writable ? $0 : nil } ?? unique(shelves.first { $0.mode.writable }?.id)
        let creation = writable.map {
            Creation(shelf: $0, folderID: $0.id == scope.libraryID ? scope.folderID : nil,
                     tags: tag.map { [$0] } ?? [])
        }
        return Self(shelf: scoped, library: active, folderID: scope.folderID, creation: creation)
    }
}

extension Workspace {
    var commandDestination: CommandDestination {
        CommandDestination.resolve(editor: activeEditor, scope: scope, current: current, tag: filters.tag,
                                   shelves: shelves, indexes: indexes)
    }

    var commandShelf: Shelf? { commandDestination.shelf }
    var commandFolderID: UUID? { commandDestination.folderID }
    var commandLibrary: Shelf? { commandDestination.library }
    var commandFolderParent: Shelf? {
        if activeEditorID != nil || scope.libraryID != nil { return commandShelf }
        return writable.first
    }

    func commandDestinationChanged(_ editor: EditorSession) {
        guard activeEditor === editor else { return }
        // Menu items such as Publish capture the selected location. Observe
        // destination changes, without rebuilding the scene on every keystroke.
        objectWillChange.send()
        Desktop.log.info("Updated active tab command destination")
    }

    func rejectInvalidDestination() {
        Desktop.log.warning("Blocked unavailable command destination")
        errorMessage = CommandDestination.unavailable
    }
}
