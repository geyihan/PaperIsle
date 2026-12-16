import SwiftUI
import OSLog
import IsleCore

enum ReadOnlyTabPolicy {
    static let unavailable = "只读文档已变化或无法访问，请在知识库中重新打开。"
    static let symbol = "lock"
    static let matchKey = "g"
    static let captureKey = "h"
}

/// Keep the identity of the opening snapshot, never an entire stale shelf.
/// Display and attachment actions always receive the live, verified entry.
struct ReadOnlyTab {
    private let revision: ReadingRevision
    private let root: URL
    private let original: Document

    init(_ entry: Entry) {
        revision = ReadingRevision(entry)
        root = entry.library.root
        original = entry.doc
    }

    func matches(_ entry: Entry) -> Bool {
        guard ReadingRevision(entry) == revision, entry.library.root == root, entry.doc == original,
              LibraryBaseline.digest(entry.doc, path: nil) == LibraryBaseline.digest(original, path: nil)
        else { return false }
        for (source, prior) in zip(entry.doc.sources, original.sources) {
            guard source.segments.elementsEqual(prior.segments, by: {
                $0.locator.utf8.elementsEqual($1.locator.utf8) && $0.text.utf8.elementsEqual($1.text.utf8)
            }) else { return false }
        }
        return true
    }

    func resolve(in shelves: [Shelf]) -> Entry? {
        guard revision.mode == .readOnly || revision.mode == .example, root.isFileURL else { return nil }
        let candidates = shelves.filter { $0.id == revision.key.library }
        guard candidates.count == 1, let shelf = candidates.first, shelf.mode == revision.mode,
              shelf.library.root == root, shelf.library.revision == revision.libraryRevision,
              shelf.library.documents.count <= Policy.maxTopics else { return nil }
        let documents = shelf.library.documents.filter { $0.id == revision.key.document }
        guard documents.count == 1, let live = documents.first else { return nil }
        let entry = Entry(library: shelf.library, mode: shelf.mode, doc: live)
        return matches(entry) ? entry : nil
    }
}

extension EditorTabState {
    /// A reader can be in a different library than the browser behind it.
    /// Keep the browser scope intact when directing a menu command.
    var readingScope: Scope? {
        guard let tab = active, tab.isReadOnly else { return nil }
        return .place(tab.key.library, tab.original.folderID)
    }

    /// An old selection callback must not act on another tab, including a
    /// second visit to the same article after closing the original reader.
    func permitsReading(_ entry: Entry, from tabID: UUID?, selected: Entry?, browsing: Bool, in shelves: [Shelf]) -> Bool {
        guard selection == tabID else { return false }
        if tabID != nil {
            guard let reading = active?.reading, reading.matches(entry) else { return false }
            return reading.resolve(in: shelves) != nil
        }
        guard !browsing, let selected else { return false }
        return selected.library.root == entry.library.root && ReadingRevision(selected) == ReadingRevision(entry)
    }

    mutating func openReadOnly(_ entry: Entry, in shelves: [Shelf]) throws {
        guard let tab = EditorSession(reading: entry, in: shelves) else { throw Problem(ReadOnlyTabPolicy.unavailable) }
        if let existing = editor(for: entry.id) {
            guard existing.isReadOnly else { throw TabPolicy.inUse }
            guard existing.reading?.resolve(in: shelves) != nil else { throw Problem(ReadOnlyTabPolicy.unavailable) }
            select(existing.id)
        } else {
            open(tab)
        }
    }

    mutating func pruneReadOnlyTabs(in shelves: [Shelf]) -> Int {
        let expired = tabs.filter { $0.isReadOnly && $0.reading?.resolve(in: shelves) == nil }
        // Automatic invalidation should not bring an unrelated writer forward.
        if expired.contains(where: { $0.id == selection }) { select(nil) }
        for tab in expired { remove(tab) }
        return expired.count
    }
}

extension Workspace {
    var commandShelf: Shelf? {
        guard let scope = tabState.readingScope else { return scopedShelf }
        return shelves.first { $0.id == scope.libraryID && !$0.mode.writable }
    }

    var commandFolderID: UUID? { (tabState.readingScope ?? scope).folderID }
    var commandLibrary: Shelf? { tabState.readingScope == nil ? active : commandShelf }
    var writingActive: Bool { activeEditor?.isReadOnly == false }

    func openReadOnlyTab(_ entry: Entry) {
        guard canSwitchEditor, panel == nil else { NSSound.beep(); return }
        do {
            try tabState.openReadOnly(entry, in: shelves)
            Desktop.log.info("Opened read-only document tab")
        } catch { report(error) }
    }

    func pruneReadOnlyTabs() {
        guard editorTabs.contains(where: \.isReadOnly) else { return }
        var next = tabState
        let count = next.pruneReadOnlyTabs(in: shelves)
        guard count > .zero else { return }
        // Source details live on the main window, outside the tab's view tree.
        if let prior = activeEditor, prior.isReadOnly, next.active !== prior {
            switch panel {
            case let .source(entry, _, _) where entry.id == prior.key: panel = nil
            case let .recognition(.original(key, _)) where key == prior.key: panel = nil
            default: break
            }
        }
        tabState = next
        Desktop.log.info("Closed expired read-only tabs, count \(count, privacy: .public)")
    }

    fileprivate func enterReadingPage(_ key: EntryKey) {
        guard canSwitchEditor, panel == nil,
              let entry = activeEditor?.reading?.resolve(in: shelves), entry.id == key else { return }
        activateEditor(nil)
        guard activeEditorID == nil else { return }
        navigate(entry.id)
    }
}

/// Only the active reader subscribes to global find, outline and selection
/// commands. ReadingHistory restores its page and offset after switching tabs.
struct ReadOnlyTabPane: View {
    private enum Layout {
        static let find = "文内查找 ⌘F", findIcon = "magnifyingglass"
        static let outline = "目录与原文 ⌥⌘T", outlineIcon = "list.bullet.indent"
        static let open = "进入阅读页", openIcon = "book"
    }

    @ObservedObject var model: Workspace
    let entry: Entry
    let tabID: UUID

    var body: some View {
        VStack(spacing: .zero) {
            HStack(spacing: MistLayout.interval) {
                Label(entry.mode.label, systemImage: ReadOnlyTabPolicy.symbol).fixedSize()
                Text(verbatim: entry.libraryName).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: .zero)
                IconButton(Layout.outlineIcon, Layout.outline) { model.readingActions.send(.outline) }
                IconButton(Layout.findIcon, Layout.find) { model.readingActions.send(.find) }
                Button { model.enterReadingPage(entry.id) } label: {
                    Label(Layout.open, systemImage: Layout.openIcon)
                }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
            }
            .font(.callout).foregroundStyle(Ink.secondary)
            .padding(.horizontal, MistLayout.toolbarInset).padding(.vertical, MistLayout.gap)
            .disabled(model.inProgress || model.leavingEditors)
            Divider()
            Reader(model: model, entry: entry, tabID: tabID).id(ReadingRevision(entry))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(model.focus ? Ink.paper : Ink.sheet)
    }
}
