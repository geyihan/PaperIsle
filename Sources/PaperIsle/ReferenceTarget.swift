import SwiftUI
import IsleCore
import OSLog

enum ReferencePolicy {
    static let open = "在右侧打开"
    static let close = "关闭参考栏"
    static let swap = "交换左右文章"
    static let promote = "在主区域打开"
    static let find = "在参考文章中查找"
    static let main = "返回正文"
    static let title = "参考"
    static let resetClicks = 2
    static let singleMatch = 1
    static let drag = "调整参考栏宽度"
    static let unavailable = "参考文章或所在的知识库已变化，请重新选择。"
    static let chooseOther = "请选择另一篇文章作为参考。"
    static let saveHint = "参考栏只读。请先点左侧笔记，再保存。"
    static let openSymbol = "rectangle.righthalf.inset.filled"
    static let exitSymbol = "xmark"
    static let swapSymbol = "arrow.left.arrow.right"
    static let promoteSymbol = "arrow.left"
    static let findSymbol = "magnifyingglass"
    static let mainSymbol = "doc.text"
    static let initialFraction: CGFloat = 0.37
    static let compactBelow: CGFloat = 720
    static let leftMinimum = WritingPaneLayout.minimumEditor
    static let rightMinimum: CGFloat = 282
    static let divider: CGFloat = 9
    static let grip: CGFloat = 3
    static let length: CGFloat = 28
    static let step: CGFloat = 32
    static let precision: CGFloat = 1

    static func width(total: CGFloat, preferred: CGFloat?, split: Bool = false) -> CGFloat {
        guard total.isFinite, total > divider else { return .zero }
        let available = total - divider
        let reserved = split ? WritingPaneLayout.minimumSplit : leftMinimum
        let maximum = min(available, max(rightMinimum, available - reserved))
        let value = preferred.flatMap { $0.isFinite ? $0 : nil } ?? (available * initialFraction)
        return min(maximum, max(rightMinimum, value))
    }
}

/// Identity, never a retained copy of an unmounted document. An open editor may
/// have unsaved text; the reference borrows that input without creating a writer.
struct ReferenceTarget: Equatable {
    let key: EntryKey
    let root: URL
    let mode: AccessMode
    let tabID: UUID?

    @MainActor
    static func make(tab: EditorSession, shelves: [Shelf]) -> Self? {
        guard let shelf = shelves.first(where: { $0.id == tab.key.library }) else { return nil }
        let value = Self(key: tab.key, root: shelf.library.root, mode: shelf.mode, tabID: tab.id)
        return value.resolve(shelves: shelves, tabs: [tab]) == nil ? nil : value
    }

    @MainActor
    func resolve(shelves: [Shelf], tabs: [EditorSession]) -> Entry? {
        let matches = shelves.filter { $0.id == key.library }
        guard matches.count == ReferencePolicy.singleMatch, let shelf = matches.first,
              shelf.library.root == root, root.isFileURL, shelf.mode == mode else { return nil }
        let library = shelf.library
        var doc: Document
        if let tabID {
            guard let tab = tabs.first(where: { $0.id == tabID }), tab.key == key,
                  !tab.closing, !tab.sourceChanged else { return nil }
            if let reading = tab.reading {
                guard let entry = reading.resolve(in: shelves) else { return nil }
                doc = entry.doc
            } else {
                guard mode.writable, tab.acceptsCommandTarget(library),
                      !tab.existing || library.documents.contains(where: { $0.id == key.document }) else { return nil }
                doc = tab.original
                doc.title = tab.tabName
                doc.body = tab.input.body
                doc.folderID = tab.input.folderID
                doc.sources.removeAll { tab.input.removedIDs.contains($0.id) }
            }
        } else {
            guard let live = library.documents.first(where: { $0.id == key.document }) else { return nil }
            doc = live
        }
        guard doc.folderID.map({ id in library.folders.contains(where: { $0.id == id }) }) != false else { return nil }
        return Entry(library: library, mode: mode, doc: doc)
    }
}

@MainActor
final class ReferenceFocus {
    weak var reader: ReadingSession?
    weak var field: ReadingSession?

    func command(_ event: NSEvent, in window: NSWindow, model: Workspace) -> Bool {
        guard let reader, model.reference?.key == reader.entry.id, let responder = window.firstResponder,
              field === reader || reader.selectionSource?.owns(responder) == true else { return false }
        let flags = event.modifierFlags.intersection(TabPolicy.keys)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command {
            switch key {
            case TabPolicy.closeKey:
                if !event.isARepeat { model.closeReference() }
            case TabPolicy.saveKey: model.notify(ReferencePolicy.saveHint)
            case String(MarkdownLayout.find.character): reader.perform(.find)
            case ReadOnlyTabPolicy.matchKey: reader.perform(.next)
            default: return false
            }
            return true
        }
        if flags == [.command, .shift], key == ReadOnlyTabPolicy.matchKey {
            reader.perform(.previous)
            return true
        }
        return false
    }
}

extension Workspace {
    var referenceEntry: Entry? { reference?.resolve(shelves: shelves, tabs: editorTabs) }

    func canReference(tab: EditorSession) -> Bool {
        activeEditorID != tab.id && !tab.closing && !tab.sourceChanged && !inProgress && panel == nil
    }

    func openReference(tab: EditorSession) {
        guard canReference(tab: tab), canSwitchEditor, editorTabs.contains(where: { $0 === tab }),
              let target = ReferenceTarget.make(tab: tab, shelves: shelves) else {
            notify(ReferencePolicy.unavailable)
            return
        }
        reference = target
        Desktop.log.info("Opened reference from another tab")
    }

    func openReference(_ entry: Entry) {
        guard panel == nil, canSwitchEditor, let shelf = shelves.first(where: { $0.id == entry.library.id }),
              FolderBrowsePolicy.current(entry, in: shelf, scope: .place(shelf.id, entry.doc.folderID)) != nil else {
            notify(ReferencePolicy.unavailable)
            return
        }
        guard activeEditor?.key != entry.id else { notify(ReferencePolicy.chooseOther); return }
        if let tab = editor(for: entry.id) { openReference(tab: tab); return }
        reference = ReferenceTarget(key: entry.id, root: shelf.library.root, mode: shelf.mode, tabID: nil)
        Desktop.log.info("Opened reference from library")
    }

    func closeReference() {
        reference = nil
        referenceFocus.reader = nil
        referenceFocus.field = nil
    }

    func reconcileReference(previous: EditorTabState? = nil) {
        guard let target = reference else { return }
        if activeEditor?.key == target.key {
            if let prior = previous?.active, prior.key != target.key, editorTabs.contains(where: { $0 === prior }),
               let other = ReferenceTarget.make(tab: prior, shelves: shelves) {
                reference = other
            } else { closeReference() }
        } else if referenceEntry == nil {
            closeReference()
            Desktop.log.info("Released expired reference")
        }
    }

    func swapReference() {
        guard panel == nil, canSwitchEditor, let target = reference, let entry = referenceEntry else { return }
        // Only the existing tab activation path may acquire the other writer.
        // A draft decision or a failed open must leave both sides unchanged.
        if let tab = editor(for: target.key) { activateEditor(tab.id) }
        else if entry.mode.writable { edit(entry) }
        else { openReadOnlyTab(entry) }
    }
}
